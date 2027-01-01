import Darwin
import Foundation

HostExecution.runTerminalHelperIfNeeded()

let services: AppServices
do {
    services = try AppServices()
} catch {
    fputs("SwiptermHost: \(error.diagnosticMessage)\n", stderr)
    exit(1)
}

let terminations = [SIGINT, SIGTERM].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler {
        MainActor.assumeIsolated {
            services.system.shutDown()
        }
    }
    source.activate()
    return source
}

Task {
    do {
        try await services.bootstrap()
    } catch {
        AppDatabase.report(error)
    }
}

RunLoop.main.run()
