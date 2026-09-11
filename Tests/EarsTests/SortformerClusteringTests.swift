import Foundation
import Testing
@testable import Ears
@testable import EarsDiarization

// MARK: - Reference oracle

/// Pre-TSK-71 implementation of `ExperimentalSortformerClustering`, kept verbatim as the
/// equivalence oracle for the cached-distance rewrite. Do not optimize or "fix" it: every
/// production result with `maximumClusterCount == nil` must match it bit for bit.
private enum ReferenceSortformerClustering {
    private struct Cluster {
        var members: [Int]
        var centroid: [Float]
        var weight: TimeInterval
    }

    static func assignments(
        embeddings: [[Float]],
        durations: [TimeInterval],
        threshold: Float,
        minimumClusterDuration: TimeInterval
    ) -> [Int] {
        guard !embeddings.isEmpty, embeddings.count == durations.count else { return [] }
        var clusters = embeddings.indices.map { index in
            Cluster(members: [index], centroid: normalized(embeddings[index]), weight: durations[index])
        }
        while clusters.count > 1, let closest = closestPair(in: clusters), closest.distance <= threshold {
            merge(source: closest.right, into: closest.left, clusters: &clusters)
        }
        while clusters.count > 1,
              let source = clusters.indices.min(by: { clusters[$0].weight < clusters[$1].weight }),
              clusters[source].weight < minimumClusterDuration {
            let destination = clusters.indices
                .filter { $0 != source }
                .min {
                    cosineDistance(clusters[source].centroid, clusters[$0].centroid)
                        < cosineDistance(clusters[source].centroid, clusters[$1].centroid)
                }!
            merge(source: source, into: destination, clusters: &clusters)
        }
        var result = [Int](repeating: -1, count: embeddings.count)
        for (clusterIndex, cluster) in clusters.enumerated() {
            for member in cluster.members { result[member] = clusterIndex }
        }
        return result
    }

    private static func closestPair(in clusters: [Cluster]) -> (left: Int, right: Int, distance: Float)? {
        var best: (left: Int, right: Int, distance: Float)?
        for left in clusters.indices {
            for right in clusters.indices where right > left {
                let distance = cosineDistance(clusters[left].centroid, clusters[right].centroid)
                if best == nil || distance < best!.distance { best = (left, right, distance) }
            }
        }
        return best
    }

    private static func merge(source: Int, into destination: Int, clusters: inout [Cluster]) {
        let sourceCluster = clusters[source]
        let destinationCluster = clusters[destination]
        let totalWeight = sourceCluster.weight + destinationCluster.weight
        let centroid = normalized(zip(sourceCluster.centroid, destinationCluster.centroid).map { pair in
            Float(
                (Double(pair.0) * sourceCluster.weight + Double(pair.1) * destinationCluster.weight)
                    / totalWeight
            )
        })
        clusters[destination] = Cluster(
            members: destinationCluster.members + sourceCluster.members,
            centroid: centroid,
            weight: totalWeight
        )
        clusters.remove(at: source)
    }

    private static func normalized(_ vector: [Float]) -> [Float] {
        let magnitude = sqrt(vector.reduce(Float.zero) { $0 + $1 * $1 })
        guard magnitude > 0 else { return vector }
        return vector.map { $0 / magnitude }
    }

    private static func cosineDistance(_ lhs: [Float], _ rhs: [Float]) -> Float {
        1 - zip(lhs, rhs).reduce(Float.zero) { $0 + $1.0 * $1.1 }
    }
}

// MARK: - Seeded generators

struct SplitMix64 {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    mutating func nextDouble() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }

    mutating func nextGaussian() -> Double {
        let u1 = max(nextDouble(), Double.leastNonzeroMagnitude)
        let u2 = nextDouble()
        return sqrt(-2 * log(u1)) * cos(2 * .pi * u2)
    }
}

struct SyntheticEmbeddingSet {
    var embeddings: [[Float]]
    var durations: [TimeInterval]
    var speakers: [Int]
}

/// `count` unit-sphere embeddings drawn from `speakers` Gaussian-jittered centroids.
/// With `jitter` 0.05 at 256 dimensions, same-speaker pairs sit near cosine distance
/// 0.39 and cross-speaker pairs near 1.0; 0.07 pushes same-speaker pairs to the 0.55
/// threshold so merge order depends on fine rounding.
func syntheticEmbeddings(
    speakers: Int,
    count: Int,
    dimension: Int,
    jitter: Double,
    seed: UInt64
) -> SyntheticEmbeddingSet {
    var random = SplitMix64(seed: seed)
    let centroids: [[Double]] = (0..<speakers).map { _ in
        let raw = (0..<dimension).map { _ in random.nextGaussian() }
        let magnitude = sqrt(raw.reduce(0) { $0 + $1 * $1 })
        return raw.map { $0 / magnitude }
    }
    var embeddings: [[Float]] = []
    var durations: [TimeInterval] = []
    var assigned: [Int] = []
    for index in 0..<count {
        let speaker = Int(random.next() % UInt64(speakers))
        let raw = centroids[speaker].map { $0 + jitter * random.nextGaussian() }
        let magnitude = sqrt(raw.reduce(0) { $0 + $1 * $1 })
        embeddings.append(raw.map { Float($0 / magnitude) })
        let duration = index % 10 == 9
            ? 0.8 + random.nextDouble() * 1.2
            : 0.8 + random.nextDouble() * 7.2
        durations.append(duration)
        assigned.append(speaker)
    }
    return SyntheticEmbeddingSet(embeddings: embeddings, durations: durations, speakers: assigned)
}

private func expectMatchesReference(
    _ set: SyntheticEmbeddingSet,
    threshold: Float = ExperimentalSortformerDiarizationBackend.clusteringThreshold,
    minimumClusterDuration: TimeInterval = ExperimentalSortformerDiarizationBackend.minimumClusterDuration,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    let expected = ReferenceSortformerClustering.assignments(
        embeddings: set.embeddings,
        durations: set.durations,
        threshold: threshold,
        minimumClusterDuration: minimumClusterDuration
    )
    let actual = ExperimentalSortformerClustering.assignments(
        embeddings: set.embeddings,
        durations: set.durations,
        threshold: threshold,
        minimumClusterDuration: minimumClusterDuration
    )
    #expect(actual == expected, sourceLocation: sourceLocation)
}

// MARK: - Equivalence with the pre-TSK-71 implementation

// TSK-71: The cached-distance clusterer reproduces the reference labels on synthetic speakers.
@Test func sortformerClusteringMatchesReferenceOnSyntheticSpeakers() {
    // The cubic reference keeps the largest size modest so the default suite stays quick.
    for speakers in [2, 3, 6] {
        for count in [12, 40] {
            for seed in UInt64(1)...2 {
                for jitter in [0.05, 0.07] {
                    let set = syntheticEmbeddings(
                        speakers: speakers, count: count, dimension: 256, jitter: jitter, seed: seed
                    )
                    expectMatchesReference(set)
                }
            }
        }
    }
    for jitter in [0.05, 0.07] {
        let set = syntheticEmbeddings(speakers: 3, count: 80, dimension: 256, jitter: jitter, seed: 3)
        expectMatchesReference(set)
    }
}

// TSK-71: Exactly tied distances resolve to the same pair as the reference scan order.
@Test func sortformerClusteringMatchesReferenceUnderExactTies() {
    var random = SplitMix64(seed: 7)
    let prototypes: [[Float]] = (0..<8).map { index in
        var vector = [Float](repeating: 0, count: 8)
        vector[index] = 1
        vector[(index + 1) % 8] = 0.5
        return vector
    }
    let embeddings = (0..<96).map { index in prototypes[index % 8] }
    let durations = (0..<96).map { _ in [0.8, 3.0, 12.0][Int(random.next() % 3)] }
    let set = SyntheticEmbeddingSet(embeddings: embeddings, durations: durations, speakers: [])
    expectMatchesReference(set)
    expectMatchesReference(set, threshold: 0.3)
    expectMatchesReference(set, threshold: 0.9)
}

// TSK-71: Low-dimensional inputs, where rounding coincidences are frequent, still match.
@Test func sortformerClusteringMatchesReferenceInLowDimensions() {
    for seed in UInt64(1)...3 {
        let set = syntheticEmbeddings(speakers: 4, count: 200, dimension: 3, jitter: 0.3, seed: seed)
        expectMatchesReference(set)
    }
}

// TSK-71: Inputs that are not unit vectors go through the same normalization as before.
@Test func sortformerClusteringMatchesReferenceWithUnnormalizedInputs() {
    var random = SplitMix64(seed: 11)
    var set = syntheticEmbeddings(speakers: 3, count: 60, dimension: 5, jitter: 0.2, seed: 5)
    set.embeddings = set.embeddings.map { vector in
        let scale = Float(0.1 + random.nextDouble() * 20)
        return vector.map { $0 * scale }
    }
    set.embeddings[0] = [Float](repeating: 0, count: 5)
    expectMatchesReference(set)
}

// TSK-71: Short-cluster absorption merges into destinations on both sides of the source.
@Test func sortformerClusteringMatchesReferenceWhenAbsorbingShortClusters() {
    for seed in UInt64(1)...3 {
        var set = syntheticEmbeddings(speakers: 5, count: 40, dimension: 4, jitter: 0.15, seed: seed)
        var random = SplitMix64(seed: seed &+ 100)
        set.durations = set.durations.map { _ in 0.8 + random.nextDouble() * 4 }
        expectMatchesReference(set, threshold: 0.000001)
        expectMatchesReference(set, threshold: 0.000001, minimumClusterDuration: 60)
    }
}

// TSK-71: Degenerate inputs behave exactly as before.
@Test func sortformerClusteringHandlesDegenerateInputs() {
    #expect(ExperimentalSortformerClustering.assignments(
        embeddings: [], durations: [], threshold: 0.55, minimumClusterDuration: 10
    ) == [])
    #expect(ExperimentalSortformerClustering.assignments(
        embeddings: [[1, 0]], durations: [1, 2], threshold: 0.55, minimumClusterDuration: 10
    ) == [])
    #expect(ExperimentalSortformerClustering.assignments(
        embeddings: [[1, 0]], durations: [1], threshold: 0.55, minimumClusterDuration: 10
    ) == [0])
    #expect(ExperimentalSortformerClustering.assignments(
        embeddings: [[1, 0], [1, 0], [1, 0]], durations: [1, 1, 1], threshold: 0.55, minimumClusterDuration: 10
    ) == [0, 0, 0])
    #expect(ExperimentalSortformerClustering.assignments(
        embeddings: [[0, 0], [0, 0]], durations: [12, 12], threshold: 0.55, minimumClusterDuration: 10
    ) == [0, 1])
}

// MARK: - Soft speaker cap

private func capped(
    _ embeddings: [[Float]],
    durations: [TimeInterval],
    threshold: Float = 0.000001,
    cap: Int?
) -> [Int] {
    ExperimentalSortformerClustering.assignments(
        embeddings: embeddings,
        durations: durations,
        threshold: threshold,
        minimumClusterDuration: 10,
        maximumClusterCount: cap
    )
}

// TSK-71: The cap merges the closest clusters first and stops at the requested count.
@Test func sortformerClusteringCapMergesClosestClustersFirst() {
    let embeddings: [[Float]] = [
        [1, 0, 0, 0],
        [0.9, 0.1, 0, 0],
        [0, 0, 1, 0],
        [0, 0, 0.9, 0.1],
        [0, 1, 0, 0],
    ]
    let durations: [TimeInterval] = [12, 12, 12, 12, 12]

    let three = capped(embeddings, durations: durations, cap: 3)
    #expect(Set(three).count == 3)
    #expect(three[0] == three[1])
    #expect(three[2] == three[3])
    #expect(three[4] != three[0] && three[4] != three[2])

    let one = capped(embeddings, durations: durations, cap: 1)
    #expect(one == [0, 0, 0, 0, 0])
}

// TSK-71: A cap at or above the natural count, nil, or below one changes nothing.
@Test func sortformerClusteringCapAboveCountOrInvalidIsNoOp() {
    let set = syntheticEmbeddings(speakers: 4, count: 60, dimension: 32, jitter: 0.05, seed: 21)
    let uncapped = ReferenceSortformerClustering.assignments(
        embeddings: set.embeddings, durations: set.durations, threshold: 0.55, minimumClusterDuration: 10
    )
    let natural = Set(uncapped).count
    #expect(natural >= 2)
    for cap in [nil, natural, natural + 1, 100, 0, -3] {
        #expect(capped(set.embeddings, durations: set.durations, threshold: 0.55, cap: cap) == uncapped)
    }
}

// TSK-71: Short clusters are absorbed before the cap counts, so fragments never force two real voices together.
@Test func sortformerClusteringCapAppliesAfterShortClusterAbsorption() {
    // B and C are the closest pair; D is a 5 s fragment nearest A.
    let embeddings: [[Float]] = [
        [1, 0, 0, 0],
        [0, 1, 0.5, 0],
        [0, 0.5, 1, 0],
        [0.6, 0, 0, 0.8],
    ]
    let assignments = capped(embeddings, durations: [300, 200, 150, 5], cap: 3)

    #expect(Set(assignments).count == 3)
    #expect(assignments[3] == assignments[0])
    #expect(assignments[1] != assignments[2])
}

// TSK-71: Capped labels stay numbered by seed order of the surviving clusters.
@Test func sortformerClusteringCapKeepsLabelsInSeedOrder() {
    let embeddings: [[Float]] = [[0, 1, 0], [1, 0, 0], [0.9, 0.1, 0], [0, 0, 1]]
    let assignments = capped(embeddings, durations: [12, 12, 12, 12], cap: 3)

    #expect(assignments == [0, 1, 1, 2])
}

// MARK: - Scaling

// TSK-71: A realistic window count clusters in well under the old cubic budget.
// The pre-TSK-71 scan needed minutes for these sizes in either configuration.
@Test func sortformerClusteringHandlesOneThousandWindowsQuickly() {
    #if DEBUG
    let count = 600
    let budget: Duration = .seconds(30)
    #else
    let count = 1000
    let budget: Duration = .seconds(3)
    #endif
    let set = syntheticEmbeddings(speakers: 4, count: count, dimension: 256, jitter: 0.05, seed: 99)
    var labels: [Int] = []
    let elapsed = ContinuousClock().measure {
        labels = ExperimentalSortformerClustering.assignments(
            embeddings: set.embeddings, durations: set.durations, threshold: 0.55, minimumClusterDuration: 10
        )
    }

    #expect(Set(labels).count == 4)
    #expect(elapsed < budget, "clustering \(count) windows took \(milliseconds(elapsed)) ms")
}

// TSK-71: Recorded scaling of the clusterer against window count (opt-in; run with -c release).
@Test func sortformerClusteringBenchmarkScalesWithWindowCount() {
    guard ProcessInfo.processInfo.environment["EARS_RUN_CLUSTERING_BENCHMARK"] == "1" else { return }
    #if DEBUG
    let referenceLimit = 500
    let budget: Duration = .seconds(20)
    #else
    let referenceLimit = 1000
    let budget: Duration = .seconds(2)
    #endif
    let clock = ContinuousClock()
    var elapsedByCount: [Int: Duration] = [:]
    for count in [250, 500, 1000, 2000, 4000] {
        let set = syntheticEmbeddings(speakers: 4, count: count, dimension: 256, jitter: 0.05, seed: 42)
        var newLabels: [Int] = []
        let newElapsed = clock.measure {
            newLabels = ExperimentalSortformerClustering.assignments(
                embeddings: set.embeddings, durations: set.durations, threshold: 0.55, minimumClusterDuration: 10
            )
        }
        elapsedByCount[count] = newElapsed
        var oldMilliseconds = "n/a"
        if count <= referenceLimit {
            var oldLabels: [Int] = []
            let oldElapsed = clock.measure {
                oldLabels = ReferenceSortformerClustering.assignments(
                    embeddings: set.embeddings, durations: set.durations, threshold: 0.55, minimumClusterDuration: 10
                )
            }
            #expect(oldLabels == newLabels)
            oldMilliseconds = String(format: "%.1f", milliseconds(oldElapsed))
        }
        print(String(
            format: "CLUSTERING_BENCHMARK n=%d old_ms=%@ new_ms=%.1f clusters=%d",
            count, oldMilliseconds, milliseconds(newElapsed), Set(newLabels).count
        ))
    }

    #expect(elapsedByCount[4000]! < budget)
    #expect(elapsedByCount[4000]! / elapsedByCount[2000]! < 6)
}
