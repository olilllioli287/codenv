import Foundation

/// 在背景執行緒跑一個子程序並等結果，保證「逾時一定回得來」（07-33）：
/// - 逾時器在寫 stdin 之前就排好；寫 stdin 另開執行緒（對方不讀、輸入又比管子大時，寫入會卡住，不能讓它擋住逾時）
/// - 逾時先 SIGTERM，3 秒後還活著就 SIGKILL（擋掉 SIGTERM 的程式不會讓 waitUntilExit 永遠等）
/// - 子程序結束後，孫程序可能還抓著 stdout／stderr 管線不放（EOF 永遠不來）：只再等 drainGrace 秒，不無限等
enum BoundedProcess {
    struct Result {
        let stdout: Data
        let stderr: Data
        let timedOut: Bool
        let status: Int32
        let reason: Process.TerminationReason
        let stdoutTruncated: Bool
        let stderrTruncated: Bool
    }

    /// 每個串流最多保留 64 MiB；足以涵蓋摘要、封存輸出與程序清單，同時限制異常輸出。
    static let defaultMaxCapturedBytesPerStream = 64 * 1024 * 1024

    /// 呼叫端不能在主執行緒（會等）。run 失敗回 nil
    /// maxWait：等程序結束的最長時間（預設 timeout＋killGrace＋5 秒）。SIGKILL 殺不掉的（核心不可中斷睡眠、terminationHandler 沒來）也不讓這條執行緒永遠掛著：
    /// 超過就補殺一次、放棄等待，回 timedOut＝true、status＝-1
    /// maxCapturedBytesPerStreamForTesting 可注入較小上限；超限資料會丟棄但仍持續排空。
    static func run(_ p: Process, input: Data?, timeout: TimeInterval, drainGrace: TimeInterval = 2, killGrace: TimeInterval = 3, maxWait: TimeInterval? = nil, maxCapturedBytesPerStreamForTesting: Int? = nil) -> Result? {
        let captureLimit = max(0, maxCapturedBytesPerStreamForTesting ?? defaultMaxCapturedBytesPerStream)
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        // 子孫程序可能在 run 回傳後才關閉最後一個讀端。只讓這條管線的寫入回報 EPIPE。
        if input != nil {
            guard fcntl(inPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { return nil }
        }
        p.standardInput = inPipe; p.standardOutput = outPipe; p.standardError = errPipe
        let lock = NSLock()
        var out = Data(), err = Data()
        var outTruncated = false, errTruncated = false
        let outEOF = DispatchSemaphore(value: 0), errEOF = DispatchSemaphore(value: 0)
        func reader(_ pipe: Pipe, _ eof: DispatchSemaphore, _ retainedCount: @escaping () -> Int,
                    _ store: @escaping (Data) -> Void, _ markTruncated: @escaping () -> Void) {
            pipe.fileHandleForReading.readabilityHandler = { h in
                let d = h.availableData
                if d.isEmpty { h.readabilityHandler = nil; eof.signal(); return }
                lock.lock()
                let remaining = max(0, captureLimit - retainedCount())
                if d.count > remaining { markTruncated() }
                store(Data(d.prefix(remaining)))
                lock.unlock()
            }
        }
        reader(outPipe, outEOF, { out.count }, { out.append($0) }, { outTruncated = true })
        reader(errPipe, errEOF, { err.count }, { err.append($0) }, { errTruncated = true })
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch {
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            return nil
        }
        // 父程序這邊的寫入端不用的要關掉，不然讀的人永遠等不到 EOF
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        var timedOut = false
        let pid = p.processIdentifier
        let killer = DispatchWorkItem {
            guard p.isRunning else { return }
            lock.lock(); timedOut = true; lock.unlock()
            p.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + killGrace) { if p.isRunning { kill(pid, SIGKILL) } }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        DispatchQueue.global(qos: .utility).async {
            if let input { try? inPipe.fileHandleForWriting.write(contentsOf: input) }
            try? inPipe.fileHandleForWriting.close()
        }
        let exitedInTime = exited.wait(timeout: .now() + (maxWait ?? (timeout + killGrace + 5))) == .success
        killer.cancel()
        if !exitedInTime {
            kill(pid, SIGKILL)
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            lock.lock(); defer { lock.unlock() }
            return Result(stdout: out, stderr: err, timedOut: true, status: -1, reason: .uncaughtSignal,
                          stdoutTruncated: outTruncated, stderrTruncated: errTruncated)
        }
        _ = outEOF.wait(timeout: .now() + drainGrace)
        _ = errEOF.wait(timeout: .now() + drainGrace)
        outPipe.fileHandleForReading.readabilityHandler = nil
        errPipe.fileHandleForReading.readabilityHandler = nil
        lock.lock(); defer { lock.unlock() }
        return Result(stdout: out, stderr: err, timedOut: timedOut, status: p.terminationStatus, reason: p.terminationReason,
                      stdoutTruncated: outTruncated, stderrTruncated: errTruncated)
    }
}
