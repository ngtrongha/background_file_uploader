import Foundation

class UploadManager: NSObject {
    static let shared = UploadManager()

    private var session: URLSession!
    private let stateLock = NSLock()
    private var activeTasks: [String: URLSessionUploadTask] = [:]
    private var uploadData: [String: UploadTaskData] = [:]
    private var retryCount: [String: Int] = [:]
    private var tempFileURLs: [String: URL] = [:]
    private var progressCallbacks: [(UploadProgressData) -> Void] = []
    private var resultCallbacks: [(UploadResultData) -> Void] = []

    private let maxRetryAttempts = 3
    private let tempFolderName = "background_file_uploader_tmp"

    private var tempDirectoryURL: URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(tempFolderName, isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(
                at: dir,
                withIntermediateDirectories: true,
                attributes: nil
            )
        }
        return dir
    }

    private override init() {
        super.init()

        let config = URLSessionConfiguration.background(withIdentifier: "com.example.background_file_uploader")
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 300

        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        cleanupOrphanedTempFiles()
    }

    func addProgressCallback(_ callback: @escaping (UploadProgressData) -> Void) {
        progressCallbacks.append(callback)
    }

    func addResultCallback(_ callback: @escaping (UploadResultData) -> Void) {
        resultCallbacks.append(callback)
    }

    private func makeTempFileURL() -> URL {
        return tempDirectoryURL.appendingPathComponent("\(UUID().uuidString).tmp")
    }

    private func removeTempFile(at url: URL?) {
        guard let url = url else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func removeTempFile(named fileName: String?) {
        guard let fileName = fileName, !fileName.isEmpty else { return }
        let url = tempDirectoryURL.appendingPathComponent(fileName)
        removeTempFile(at: url)
    }

    private func cleanupOrphanedTempFiles() {
        session.getAllTasks { [weak self] tasks in
            guard let self = self else { return }
            var activeNames = Set(tasks.compactMap { $0.taskDescription })

            self.stateLock.lock()
            for url in self.tempFileURLs.values {
                activeNames.insert(url.lastPathComponent)
            }
            self.stateLock.unlock()

            let dir = self.tempDirectoryURL
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else {
                return
            }

            for item in items {
                if !activeNames.contains(item.lastPathComponent) {
                    try? FileManager.default.removeItem(at: item)
                }
            }
        }
    }

    func uploadFile(taskData: UploadTaskData) throws -> String {
        let fileURL = URL(fileURLWithPath: taskData.filePath)

        guard FileManager.default.fileExists(atPath: taskData.filePath) else {
            throw NSError(domain: "UploadManager", code: 404, userInfo: [NSLocalizedDescriptionKey: "File not found"])
        }

        guard let requestURL = URL(string: taskData.url) else {
            throw NSError(domain: "UploadManager", code: 400, userInfo: [NSLocalizedDescriptionKey: "Invalid upload URL"])
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        let tempURL = makeTempFileURL()

        do {
            try writeMultipartBody(to: tempURL, fileURL: fileURL, taskData: taskData, boundary: boundary)
        } catch {
            removeTempFile(at: tempURL)
            throw error
        }

        var request = URLRequest(url: requestURL)
        request.httpMethod = taskData.method
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        for (key, value) in taskData.headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        let uploadTask = session.uploadTask(with: request, fromFile: tempURL)
        uploadTask.taskDescription = tempURL.lastPathComponent

        stateLock.lock()
        activeTasks[taskData.uploadId] = uploadTask
        uploadData[taskData.uploadId] = taskData
        retryCount[taskData.uploadId] = 0
        tempFileURLs[taskData.uploadId] = tempURL
        stateLock.unlock()

        uploadTask.resume()

        return taskData.uploadId
    }

    func cancelUpload(uploadId: String) -> Bool {
        stateLock.lock()
        guard let task = activeTasks.removeValue(forKey: uploadId) else {
            stateLock.unlock()
            return false
        }
        uploadData.removeValue(forKey: uploadId)
        retryCount.removeValue(forKey: uploadId)
        let tempURL = tempFileURLs.removeValue(forKey: uploadId)
        stateLock.unlock()

        task.cancel()
        removeTempFile(at: tempURL)
        removeTempFile(named: task.taskDescription)

        NotificationManager.shared.cancelNotification(uploadId: uploadId)

        return true
    }

    func getUploadStatus(uploadId: String) -> UploadProgressData? {
        stateLock.lock()
        let task = activeTasks[uploadId]
        stateLock.unlock()

        guard let uploadTask = task else {
            return nil
        }

        let status: UploadStatusEnum
        switch uploadTask.state {
        case .running:
            status = .uploading
        case .suspended:
            status = .queued
        case .canceling:
            status = .cancelled
        case .completed:
            status = .completed
        @unknown default:
            status = .queued
        }

        return UploadProgressData(
            uploadId: uploadId,
            bytesUploaded: uploadTask.countOfBytesSent,
            totalBytes: uploadTask.countOfBytesExpectedToSend,
            status: status
        )
    }

    private func writeAllBytes(_ data: Data, to output: OutputStream) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return
            }
            var totalWritten = 0
            while totalWritten < data.count {
                let written = output.write(baseAddress.advanced(by: totalWritten), maxLength: data.count - totalWritten)
                if written <= 0 {
                    throw output.streamError ?? NSError(
                        domain: "UploadManager",
                        code: 500,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to write multipart body to temp file"]
                    )
                }
                totalWritten += written
            }
        }
    }

    private func writeMultipartBody(
        to tempURL: URL,
        fileURL: URL,
        taskData: UploadTaskData,
        boundary: String
    ) throws {
        guard let output = OutputStream(url: tempURL, append: false) else {
            throw NSError(
                domain: "UploadManager",
                code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Failed to create multipart temp file stream"]
            )
        }
        output.open()
        defer { output.close() }

        guard let input = InputStream(url: fileURL) else {
            throw NSError(
                domain: "UploadManager",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Failed to open source file for reading"]
            )
        }
        input.open()
        defer { input.close() }

        let boundaryPrefix = "--\(boundary)\r\n"

        do {
            for (key, value) in taskData.fields {
                if let fieldData = "\(boundaryPrefix)Content-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n".data(using: .utf8) {
                    try writeAllBytes(fieldData, to: output)
                }
            }

            let fileHeader = "\(boundaryPrefix)Content-Disposition: form-data; name=\"\(taskData.fileFieldName)\"; filename=\"\(fileURL.lastPathComponent)\"\r\nContent-Type: application/octet-stream\r\n\r\n"
            if let headerData = fileHeader.data(using: .utf8) {
                try writeAllBytes(headerData, to: output)
            }

            let bufferSize = 64 * 1024
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
            defer { buffer.deallocate() }

            while input.hasBytesAvailable {
                let bytesRead = input.read(buffer, maxLength: bufferSize)
                if bytesRead < 0 {
                    throw input.streamError ?? NSError(
                        domain: "UploadManager",
                        code: 500,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to read source file"]
                    )
                }
                if bytesRead == 0 {
                    break
                }
                var totalWritten = 0
                while totalWritten < bytesRead {
                    let written = output.write(buffer.advanced(by: totalWritten), maxLength: bytesRead - totalWritten)
                    if written <= 0 {
                        throw output.streamError ?? NSError(
                            domain: "UploadManager",
                            code: 500,
                            userInfo: [NSLocalizedDescriptionKey: "Failed to write file data to temp file"]
                        )
                    }
                    totalWritten += written
                }
            }

            if let footerData = "\r\n--\(boundary)--\r\n".data(using: .utf8) {
                try writeAllBytes(footerData, to: output)
            }
        } catch {
            removeTempFile(at: tempURL)
            throw error
        }
    }

    private func notifyProgress(_ progress: UploadProgressData) {
        for callback in progressCallbacks {
            callback(progress)
        }
    }

    private func notifyResult(_ result: UploadResultData) {
        for callback in resultCallbacks {
            callback(result)
        }
    }

    private func retryUpload(uploadId: String) {
        stateLock.lock()
        guard let taskData = uploadData[uploadId] else {
            stateLock.unlock()
            return
        }

        let currentRetry = retryCount[uploadId] ?? 0
        guard currentRetry < maxRetryAttempts else {
            uploadData.removeValue(forKey: uploadId)
            retryCount.removeValue(forKey: uploadId)
            stateLock.unlock()

            let result = UploadResultData(
                uploadId: uploadId,
                status: .failed,
                statusCode: nil,
                response: nil,
                error: "Upload failed after \(maxRetryAttempts) retries"
            )
            notifyResult(result)

            if taskData.showNotification {
                NotificationManager.shared.showCompletionNotification(
                    uploadId: uploadId,
                    title: taskData.notificationTitle ?? "Upload failed",
                    description: "Upload failed after \(maxRetryAttempts) retries",
                    isSuccess: false
                )
            }
            return
        }

        retryCount[uploadId] = currentRetry + 1
        stateLock.unlock()

        if taskData.showNotification {
            NotificationManager.shared.showRetryNotification(
                uploadId: uploadId,
                title: taskData.notificationTitle ?? "Uploading file",
                description: "Retrying... (Attempt \(currentRetry + 1) of \(maxRetryAttempts))"
            )
        }

        let delay = pow(2.0, Double(currentRetry)) // 1, 2, 4 seconds
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.performRetry(uploadId: uploadId, taskData: taskData)
        }
    }

    private func performRetry(uploadId: String, taskData: UploadTaskData) {
        stateLock.lock()
        let stillActive = uploadData[uploadId] != nil
        stateLock.unlock()

        guard stillActive else {
            return
        }

        let fileURL = URL(fileURLWithPath: taskData.filePath)

        guard FileManager.default.fileExists(atPath: taskData.filePath) else {
            stateLock.lock()
            uploadData.removeValue(forKey: uploadId)
            retryCount.removeValue(forKey: uploadId)
            stateLock.unlock()

            let result = UploadResultData(
                uploadId: uploadId,
                status: .failed,
                statusCode: nil,
                response: nil,
                error: "File not found"
            )
            notifyResult(result)
            return
        }

        guard let requestURL = URL(string: taskData.url) else {
            stateLock.lock()
            uploadData.removeValue(forKey: uploadId)
            retryCount.removeValue(forKey: uploadId)
            stateLock.unlock()

            let result = UploadResultData(
                uploadId: uploadId,
                status: .failed,
                statusCode: nil,
                response: nil,
                error: "Invalid upload URL"
            )
            notifyResult(result)
            return
        }

        let boundary = "Boundary-\(UUID().uuidString)"
        let tempURL = makeTempFileURL()

        do {
            try writeMultipartBody(to: tempURL, fileURL: fileURL, taskData: taskData, boundary: boundary)

            var request = URLRequest(url: requestURL)
            request.httpMethod = taskData.method
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

            for (key, value) in taskData.headers {
                request.setValue(value, forHTTPHeaderField: key)
            }

            let uploadTask = session.uploadTask(with: request, fromFile: tempURL)
            uploadTask.taskDescription = tempURL.lastPathComponent

            stateLock.lock()
            if uploadData[uploadId] == nil {
                stateLock.unlock()
                removeTempFile(at: tempURL)
                return
            }
            activeTasks[uploadId] = uploadTask
            tempFileURLs[uploadId] = tempURL
            stateLock.unlock()

            uploadTask.resume()
        } catch {
            removeTempFile(at: tempURL)

            stateLock.lock()
            uploadData.removeValue(forKey: uploadId)
            retryCount.removeValue(forKey: uploadId)
            stateLock.unlock()

            let result = UploadResultData(
                uploadId: uploadId,
                status: .failed,
                statusCode: nil,
                response: nil,
                error: error.localizedDescription
            )
            notifyResult(result)
        }
    }
}

// MARK: - URLSessionDelegate
extension UploadManager: URLSessionDelegate, URLSessionTaskDelegate, URLSessionDataDelegate {

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        stateLock.lock()
        guard let uploadId = activeTasks.first(where: { $0.value == task })?.key else {
            stateLock.unlock()
            return
        }
        let taskData = uploadData[uploadId]
        stateLock.unlock()

        let fraction = totalBytesExpectedToSend > 0
            ? Double(totalBytesSent) / Double(totalBytesExpectedToSend)
            : 0.0
        NSLog("[UploadWorker] Upload Progress - ID: %@, Bytes: %lld/%lld (%.1f%%)", uploadId, totalBytesSent, totalBytesExpectedToSend, fraction * 100)

        let progress = UploadProgressData(
            uploadId: uploadId,
            bytesUploaded: totalBytesSent,
            totalBytes: totalBytesExpectedToSend,
            status: .uploading
        )

        notifyProgress(progress)

        if let taskData = taskData, taskData.showNotification {
            let title = taskData.notificationTitle ?? "Uploading file"
            let description = taskData.notificationDescription ?? URL(fileURLWithPath: taskData.filePath).lastPathComponent

            NotificationManager.shared.showProgressNotification(
                uploadId: uploadId,
                title: title,
                description: description,
                progress: fraction
            )
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        stateLock.lock()
        guard let uploadId = activeTasks.first(where: { $0.value == task })?.key else {
            stateLock.unlock()
            // Clean up temp file even if app was relaunched by iOS and activeTasks was reset
            removeTempFile(named: task.taskDescription)
            return
        }

        let taskData = uploadData[uploadId]
        activeTasks.removeValue(forKey: uploadId)
        let tempURL = tempFileURLs.removeValue(forKey: uploadId)
        stateLock.unlock()

        removeTempFile(at: tempURL)
        removeTempFile(named: task.taskDescription)

        if let error = error {
            NSLog("[UploadWorker] Upload Failed - ID: %@, Error: %@", uploadId, error.localizedDescription)

            let nsError = error as NSError
            let isRetryable = nsError.domain == NSURLErrorDomain && (
                nsError.code == NSURLErrorTimedOut ||
                nsError.code == NSURLErrorCannotFindHost ||
                nsError.code == NSURLErrorCannotConnectToHost ||
                nsError.code == NSURLErrorNetworkConnectionLost ||
                nsError.code == NSURLErrorNotConnectedToInternet
            )

            if isRetryable {
                // Keep uploadData intact so retryUpload/performRetry can run
                retryUpload(uploadId: uploadId)
                return
            }

            stateLock.lock()
            uploadData.removeValue(forKey: uploadId)
            retryCount.removeValue(forKey: uploadId)
            stateLock.unlock()

            let result = UploadResultData(
                uploadId: uploadId,
                status: .failed,
                statusCode: nil,
                response: nil,
                error: error.localizedDescription
            )

            notifyResult(result)

            if taskData?.showNotification == true {
                let title = taskData?.notificationTitle ?? "Upload failed"
                NotificationManager.shared.showCompletionNotification(
                    uploadId: uploadId,
                    title: title,
                    description: error.localizedDescription,
                    isSuccess: false
                )
            }
        } else if let httpResponse = task.response as? HTTPURLResponse {
            NSLog("[UploadWorker] Upload Completed - ID: %@, Status Code: %ld, URL: %@", uploadId, httpResponse.statusCode, httpResponse.url?.absoluteString ?? "unknown")

            stateLock.lock()
            uploadData.removeValue(forKey: uploadId)
            retryCount.removeValue(forKey: uploadId)
            stateLock.unlock()

            let isSuccess = (200...299).contains(httpResponse.statusCode)

            let result = UploadResultData(
                uploadId: uploadId,
                status: isSuccess ? .completed : .failed,
                statusCode: httpResponse.statusCode,
                response: nil,
                error: isSuccess ? nil : "HTTP \(httpResponse.statusCode)"
            )

            notifyResult(result)

            if taskData?.showNotification == true {
                let title = taskData?.notificationTitle ?? (isSuccess ? "Upload complete" : "Upload failed")
                let description = taskData?.notificationDescription ?? URL(fileURLWithPath: taskData?.filePath ?? "").lastPathComponent

                NotificationManager.shared.showCompletionNotification(
                    uploadId: uploadId,
                    title: title,
                    description: description,
                    isSuccess: isSuccess
                )
            }
        } else {
            stateLock.lock()
            uploadData.removeValue(forKey: uploadId)
            retryCount.removeValue(forKey: uploadId)
            stateLock.unlock()
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            // Notify app delegate if needed
        }
    }
}
