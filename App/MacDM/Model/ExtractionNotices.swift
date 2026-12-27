import MacDMPost

extension NotificationService {
    /// Posts "Extracted" for each archive the post-processor unpacks. Runs until cancelled.
    func follow(_ extractions: AsyncStream<PostProcessor.Extraction>) async {
        for await extraction in extractions {
            extracted(folder: extraction.folder.path(percentEncoded: false), setID: extraction.setID)
        }
    }
}
