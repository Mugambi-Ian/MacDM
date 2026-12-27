import MacDMPost

extension NotificationService {
    /// Posts "Extracted" for each archive the post-processor unpacks. Runs until cancelled.
    func follow(_ extractions: AsyncStream<PostProcessor.Extraction>) async {
        for await extraction in extractions {
            extracted(folder: extraction.folder.path(percentEncoded: false), setID: extraction.setID)
        }
    }

    /// Tells of each archive that was to be extracted after its download and was not.
    func follow(_ failures: AsyncStream<PostProcessor.ExtractionFailure>) async {
        for await failure in failures {
            extractionFailed(failure.message, setID: failure.setID, jobID: failure.jobID)
        }
    }
}
