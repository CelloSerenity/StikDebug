import Foundation

enum JITExecution {
    struct Outcome {
        let work: KeepAliveLiveActivity.Work
        let error: Error?
        let activityEnd: Task<Void, Never>?
    }

    static func run(
        bundleID: String?,
        pid: Int? = nil,
        scriptData: Data? = nil,
        scriptName: String? = nil,
        liveContainerGuest: LiveContainerGuest? = nil,
        onScriptReady: @escaping (RunJSViewModel) -> Void
    ) -> Outcome {
        let configuration = DispatchQueue.main.sync { DeviceConnectionContext.Configuration() }
        let isLocal = configuration.targetIPAddress == DeviceConnectionContext.defaultTargetIPAddress
        let keepAlive = DebugKeepAliveLease(usesBackgroundRuntime: isLocal)
        defer { keepAlive.invalidate() }
        let failure: Error?
        do {
            try waitForDevice(configuration: configuration, keepAlive: keepAlive)
            let guestLaunch = try liveContainerGuest.map {
                try JITEnableContext.shared.prepareLiveContainerGuest($0, configuration: configuration)
            }
            let script: (data: Data, name: String)? = if let scriptData {
                (data: scriptData, name: scriptName ?? bundleID ?? "Script")
            } else if let guest = liveContainerGuest {
                ScriptStore.preferredScript(for: guest.bundleID, appName: guest.name)
                    ?? guestLaunch?.script
                    ?? ScriptStore.script(named: "universal.js")
            } else {
                bundleID.flatMap { ScriptStore.preferredScript(for: $0) }
            }
            let callback: DebugAppCallback? = if ProcessInfo.processInfo.hasTXM, let script {
                scriptCallback(data: script.data, name: script.name, resumeBundleID: pid == nil ? nil : bundleID,
                               keepAlive: keepAlive, onScriptReady: onScriptReady)
            } else {
                nil
            }
            let logger: LogFunc = { message in
                if let message { LogManager.shared.addInfoLog(message) }
            }
            if let pid {
                guard let targetPID = Int32(exactly: pid), targetPID > 0 else {
                    throw NSError(domain: "StikDebug", code: -1, userInfo: [
                        NSLocalizedDescriptionKey: String(localized: "Enter a valid process ID.")
                    ])
                }
                try JITEnableContext.shared.debugApp(withPID: targetPID, configuration: configuration,
                                                     logger: logger, jsCallback: callback)
            } else if let bundleID {
                try JITEnableContext.shared.debugApp(withBundleID: bundleID, configuration: configuration,
                                                     arguments: guestLaunch?.arguments ?? [],
                                                     logger: logger, jsCallback: callback)
            } else {
                throw NSError(domain: "StikDebug", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: String(localized: "Select an app or enter a valid PID.")
                ])
            }
            failure = nil
        } catch is CancellationError {
            failure = NSError(domain: "StikDebug", code: -1, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "The device connection settings changed. Try again.")
            ])
        } catch {
            LogManager.shared.addErrorLog(error.localizedDescription)
            failure = error
        }
        let (work, activityEnd) = keepAlive.complete(error: failure)
        return Outcome(work: work, error: failure, activityEnd: activityEnd)
    }

    private static func scriptCallback(data: Data, name: String, resumeBundleID: String?,
                                       keepAlive: DebugKeepAliveLease,
                                       onScriptReady: @escaping (RunJSViewModel) -> Void) -> DebugAppCallback {
        { pid, debugProxy, remoteServer, semaphore in
            let model = RunJSViewModel(pid: Int(pid), debugProxy: debugProxy, remoteServer: remoteServer,
                                       semaphore: semaphore, resumeBundleID: resumeBundleID)
            var succeeded = false
            keepAlive.scriptDidStart(model, name: name)
            defer {
                keepAlive.scriptDidFinish(succeeded: succeeded, output: model.activityOutput,
                                           attachUnconfirmed: model.attachUnconfirmed)
            }
            DispatchQueue.main.async { onScriptReady(model) }
            do {
                succeeded = try model.runScript(data: data, name: name,
                                               onOutput: KeepAliveLiveActivity.isEnabled ? keepAlive.scriptDidLog : nil)
            } catch {
                semaphore.signal()
                LogManager.shared.addErrorLog("Script error: \(error.localizedDescription)")
            }
            return model.didConfirmDetach
        }
    }

    private static func waitForDevice(configuration: DeviceConnectionContext.Configuration,
                                      keepAlive: DebugKeepAliveLease) throws {
        DispatchQueue.main.sync {
            startTunnelInBackground(showErrorUI: false)
        }
        var checkedTarget = configuration.targetIPAddress == DeviceConnectionContext.defaultTargetIPAddress
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        repeat {
            let state = DispatchQueue.main.sync {
                let tunnel = TunnelManager.shared
                let connected = tunnel.isConnected && tunnel.connectedConfiguration == configuration
                return (connected: connected, ready: connected && MountingProgress.shared.coolisMounted,
                        error: tunnel.lastError)
            }
            guard configuration == .init() else { throw CancellationError() }
            if let error = state.error { throw error }
            if !checkedTarget, state.connected,
               let image = try? JITEnableContext.shared.developerDiskImage(for: configuration) {
                checkedTarget = true
                if image.isAppleTV {
                    keepAlive.activate()
                }
            }
            if state.ready { return }
            Thread.sleep(forTimeInterval: 0.2)
        } while ContinuousClock.now < deadline
        throw NSError(domain: "StikDebug", code: -1, userInfo: [
            NSLocalizedDescriptionKey: "The device connection or Developer Disk Image wasn’t ready in time. Wait for StikDebug to finish connecting, then try again.".localized
        ])
    }
}
