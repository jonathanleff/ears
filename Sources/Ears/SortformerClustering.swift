import Foundation

/// Duration-weighted agglomerative clustering of speaker embeddings over cosine distance.
///
/// TSK-71: every pairwise distance is computed once into a symmetric matrix and each
/// cluster tracks its forward nearest neighbour, so a merge refreshes one row (O(n·d))
/// plus O(n) bookkeeping instead of re-evaluating all pairs. Labels are bit-identical to
/// the original full-scan implementation: dot products keep the same sequential `Float`
/// accumulation, centroids use the same `Double`-weighted formula, and ties resolve to
/// the same pair (smallest distance, then smallest seed ids) because survivors in the
/// original array were always ordered by ascending seed id.
///
/// All state is allocated up front; nothing grows per merge. The distance matrix is
/// `n² × 4` bytes (64 MB at 4,000 windows), which the backend bounds before calling in.
enum ExperimentalSortformerClustering {
    /// - Parameters:
    ///   - threshold: cosine-distance cutoff for agglomerative merges.
    ///   - minimumClusterDuration: clusters lighter than this are absorbed into their nearest
    ///     neighbour regardless of distance.
    ///   - maximumClusterCount: soft cap applied last; the closest clusters keep merging until
    ///     at most this many remain. `nil` or values below 1 leave the count unconstrained.
    /// - Returns: one label per embedding, numbered by the seed order of surviving clusters.
    static func assignments(
        embeddings: [[Float]],
        durations: [TimeInterval],
        threshold: Float,
        minimumClusterDuration: TimeInterval,
        maximumClusterCount: Int? = nil
    ) -> [Int] {
        guard !embeddings.isEmpty, embeddings.count == durations.count else { return [] }
        var state = ClusterState(embeddings: embeddings, durations: durations)

        while state.aliveCount > 1, let pair = state.closestPair(), pair.distance <= threshold {
            state.merge(source: pair.right, into: pair.left)
        }
        while state.aliveCount > 1,
              let source = state.lightestCluster(),
              state.weights[source] < minimumClusterDuration {
            state.merge(source: source, into: state.nearestCluster(to: source))
        }
        if let cap = maximumClusterCount, cap >= 1 {
            while state.aliveCount > cap, let pair = state.closestPair() {
                state.merge(source: pair.right, into: pair.left)
            }
        }
        return state.labels()
    }

    static func normalized(_ vector: [Float]) -> [Float] {
        let magnitude = sqrt(vector.reduce(Float.zero) { $0 + $1 * $1 })
        guard magnitude > 0 else { return vector }
        return vector.map { $0 / magnitude }
    }

    private struct ClusterState {
        let count: Int
        let dimension: Int
        /// Row `i` holds the normalized centroid of the cluster seeded by embedding `i`.
        private(set) var centroids: [Float]
        private(set) var weights: [TimeInterval]
        private(set) var alive: [Bool]
        private(set) var aliveCount: Int
        /// Full symmetric cosine-distance matrix; only rows and columns of live clusters are valid.
        private var distances: [Float]
        /// Nearest live cluster with a larger seed id, or -1 when none remains.
        private var nearest: [Int]
        private var nearestDistance: [Float]
        private var parent: [Int]
        private var scratch: [Float]

        init(embeddings: [[Float]], durations: [TimeInterval]) {
            count = embeddings.count
            dimension = embeddings.map(\.count).max() ?? 0
            centroids = [Float](repeating: 0, count: count * dimension)
            for (index, embedding) in embeddings.enumerated() {
                let unit = ExperimentalSortformerClustering.normalized(embedding)
                for k in unit.indices { centroids[index * dimension + k] = unit[k] }
            }
            weights = durations
            alive = [Bool](repeating: true, count: count)
            aliveCount = count
            distances = [Float](repeating: 0, count: count * count)
            nearest = [Int](repeating: -1, count: count)
            nearestDistance = [Float](repeating: 0, count: count)
            parent = Array(0..<count)
            scratch = [Float](repeating: 0, count: dimension)

            let n = count
            let d = dimension
            centroids.withUnsafeBufferPointer { c in
                distances.withUnsafeMutableBufferPointer { m in
                    for i in 0..<n {
                        for j in (i + 1)..<n {
                            let distance = 1 - Self.dot(c.baseAddress! + i * d, c.baseAddress! + j * d, d)
                            m[i * n + j] = distance
                            m[j * n + i] = distance
                        }
                    }
                }
            }
            for i in 0..<n { rescanNearest(i) }
        }

        /// Same accumulation order as `zip(lhs, rhs).reduce(Float.zero) { $0 + $1.0 * $1.1 }`.
        private static func dot(_ lhs: UnsafePointer<Float>, _ rhs: UnsafePointer<Float>, _ dimension: Int) -> Float {
            var accumulator: Float = 0
            for k in 0..<dimension { accumulator = accumulator + lhs[k] * rhs[k] }
            return accumulator
        }

        private mutating func rescanNearest(_ i: Int) {
            var best = -1
            var bestDistance: Float = 0
            let row = i * count
            for j in (i + 1)..<count where alive[j] {
                let distance = distances[row + j]
                if best < 0 || distance < bestDistance {
                    best = j
                    bestDistance = distance
                }
            }
            nearest[i] = best
            nearestDistance[i] = bestDistance
        }

        /// The lexicographically smallest `(left, right)` pair among those at minimal distance,
        /// matching the original row-major scan.
        func closestPair() -> (left: Int, right: Int, distance: Float)? {
            var best: (left: Int, right: Int, distance: Float)?
            for i in 0..<count where alive[i] && nearest[i] >= 0 {
                let distance = nearestDistance[i]
                if best == nil || distance < best!.distance {
                    best = (i, nearest[i], distance)
                }
            }
            return best
        }

        /// First live cluster (by seed id) with strictly minimal weight.
        func lightestCluster() -> Int? {
            var best: Int?
            for i in 0..<count where alive[i] {
                if let current = best {
                    if weights[i] < weights[current] { best = i }
                } else {
                    best = i
                }
            }
            return best
        }

        /// First live cluster other than `source` (by seed id) with strictly minimal distance.
        func nearestCluster(to source: Int) -> Int {
            var best = -1
            var bestDistance: Float = 0
            let row = source * count
            for j in 0..<count where alive[j] && j != source {
                let distance = distances[row + j]
                if best < 0 || distance < bestDistance {
                    best = j
                    bestDistance = distance
                }
            }
            return best
        }

        mutating func merge(source: Int, into destination: Int) {
            let sourceWeight = weights[source]
            let destinationWeight = weights[destination]
            let totalWeight = sourceWeight + destinationWeight
            let d = dimension
            let n = count

            for k in 0..<d {
                scratch[k] = Float(
                    (Double(centroids[source * d + k]) * sourceWeight
                        + Double(centroids[destination * d + k]) * destinationWeight)
                        / totalWeight
                )
            }
            let unit = ExperimentalSortformerClustering.normalized(scratch)
            for k in 0..<d { centroids[destination * d + k] = unit[k] }

            parent[source] = destination
            weights[destination] = totalWeight
            alive[source] = false
            aliveCount -= 1

            centroids.withUnsafeBufferPointer { c in
                distances.withUnsafeMutableBufferPointer { m in
                    let base = c.baseAddress!
                    for j in 0..<n where alive[j] && j != destination {
                        let distance = 1 - Self.dot(base + destination * d, base + j * d, d)
                        m[destination * n + j] = distance
                        m[j * n + destination] = distance
                    }
                }
            }

            rescanNearest(destination)
            for i in 0..<n where alive[i] && i != destination {
                if nearest[i] == source || nearest[i] == destination {
                    rescanNearest(i)
                } else if destination > i {
                    let distance = distances[i * n + destination]
                    if nearest[i] < 0
                        || distance < nearestDistance[i]
                        || (distance == nearestDistance[i] && destination < nearest[i]) {
                        nearest[i] = destination
                        nearestDistance[i] = distance
                    }
                }
            }
        }

        /// Labels survivors by ascending seed id, which is the order the original array kept.
        func labels() -> [Int] {
            var rank = [Int](repeating: -1, count: count)
            var next = 0
            for i in 0..<count where alive[i] {
                rank[i] = next
                next += 1
            }
            var roots = parent
            var result = [Int](repeating: -1, count: count)
            for i in 0..<count {
                var root = i
                while roots[root] != root { root = roots[root] }
                var walker = i
                while roots[walker] != root {
                    let following = roots[walker]
                    roots[walker] = root
                    walker = following
                }
                result[i] = rank[root]
            }
            return result
        }
    }
}
