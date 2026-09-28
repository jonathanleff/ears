import Foundation

/// What folding one speaker into another changed, so it can be taken back.
public struct SpeakerMerge: Equatable, Sendable {
    /// The speaker who was folded in, and the name they had.
    public var speakerID: String
    public var speakerName: String
    public var targetID: String
    /// The segments that were the folded-in speaker's.
    public var segmentIDs: Set<UUID>

    public init(speakerID: String, speakerName: String, targetID: String, segmentIDs: Set<UUID>) {
        self.speakerID = speakerID
        self.speakerName = speakerName
        self.targetID = targetID
        self.segmentIDs = segmentIDs
    }

    /// The merge of `speakerID` into `targetID` as `session` stands before it.
    public init(merging speakerID: String, into targetID: String, in session: TranscriptSession) {
        self.init(
            speakerID: speakerID,
            speakerName: session.speakerNames[speakerID] ?? TranscriptFormatter.defaultSpeakerName(for: speakerID),
            targetID: targetID,
            segmentIDs: Set(session.segments.filter { $0.speakerAssignment?.speakerID == speakerID }.map(\.id))
        )
    }
}

extension TranscriptSession {
    /// This session with `speakerID` folded into `targetID`: their segments
    /// become the target's, and their lines in `transcript` take the target's
    /// name, keeping body edits.
    ///
    /// Every line whose label the merge changes is relabeled, which includes
    /// unassigned microphone lines when the merge changes whether the
    /// microphone carried more than one voice. A line of the speaker's whose
    /// timestamp the user edited is found by name, as a rename finds it.
    public func mergingSpeaker(_ speakerID: String, into targetID: String, in transcript: String) -> TranscriptSession {
        let speakerName = speakerNames[speakerID] ?? TranscriptFormatter.defaultSpeakerName(for: speakerID)
        let targetName = speakerNames[targetID] ?? TranscriptFormatter.defaultSpeakerName(for: targetID)
        var merged = self
        for index in merged.segments.indices where merged.segments[index].speakerAssignment?.speakerID == speakerID {
            merged.segments[index].speakerAssignment?.speakerID = targetID
        }
        merged.speakerNames[speakerID] = nil
        merged.speakerNames[targetID] = targetName
        var relabeled = TranscriptFormatter.relabelingLines(transcript, from: self, to: merged)
        if diarizationEnabled, !SessionStore.sharesFallbackLabel(speakerName) {
            // No one keeps the name, so a line still showing it is theirs.
            relabeled = TranscriptFormatter.replacingSpeakerName(in: relabeled, oldName: speakerName, newName: targetName)
        }
        merged.userEdits = relabeled
        return merged
    }

    /// This session with `merge` taken back: the folded-in speaker's segments
    /// are theirs again, under the name they had, and so are their lines in
    /// `transcript`. The target keeps any name given since the merge.
    public func unmergingSpeaker(_ merge: SpeakerMerge, in transcript: String) -> TranscriptSession {
        var restored = self
        for index in restored.segments.indices
            where merge.segmentIDs.contains(restored.segments[index].id)
                && restored.segments[index].speakerAssignment?.speakerID == merge.targetID {
            restored.segments[index].speakerAssignment?.speakerID = merge.speakerID
        }
        restored.speakerNames[merge.speakerID] = merge.speakerName
        restored.userEdits = TranscriptFormatter.relabelingLines(transcript, from: self, to: restored)
        return restored
    }
}
