import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

/// A saved Mac.
struct MacHost: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var hostname: String
    var port: Int = 22
    var user: String

    var hostPort: String { "\(hostname):\(port)" }
    /// What the app calls this Mac: its name, or its hostname when it has none.
    var displayName: String { name.isEmpty ? hostname : name }
}

enum SSHError: LocalizedError {
    /// First connection: the user has to trust this key (`KnownHosts`).
    case unknownHostKey(String)
    /// The Mac presents a different key than the trusted one.
    case hostKeyChanged(String)
    case authFailed
    case channel(String)

    var errorDescription: String? {
        switch self {
        case .unknownHostKey(let k): return "Unknown host key \(KnownHosts.fingerprint(k))"
        case .hostKeyChanged(let k):
            return "The Mac's host key has changed (now \(KnownHosts.fingerprint(k))). Not connecting."
        case .authFailed:
            return "The Mac refused this phone's key. Add it to ~/.ssh/authorized_keys (Keys screen)."
        case .channel(let s): return s
        }
    }
}

private final class KeyAuth: NIOSSHClientUserAuthenticationDelegate {
    let user: String
    let key: NIOSSHPrivateKey
    var offered = false

    init(user: String, key: NIOSSHPrivateKey) { self.user = user; self.key = key }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard availableMethods.contains(.publicKey), !offered else {
            nextChallengePromise.fail(SSHError.authFailed)
            return
        }
        offered = true
        nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(
            username: user, serviceName: "", offer: .privateKey(.init(privateKey: key))))
    }
}

private final class HostKeyCheck: NIOSSHClientServerAuthenticationDelegate {
    let hostPort: String
    init(hostPort: String) { self.hostPort = hostPort }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let presented = KnownHosts.normalized(String(openSSHPublicKey: hostKey))
        switch KnownHosts.get(hostPort) {
        case nil: validationCompletePromise.fail(SSHError.unknownHostKey(presented))
        case presented: validationCompletePromise.succeed(())
        default: validationCompletePromise.fail(SSHError.hostKeyChanged(presented))
        }
    }
}

private final class ErrorRecorder: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any
    var error: Error?
    func errorCaught(context: ChannelHandlerContext, error: Error) {
        self.error = error
        context.close(promise: nil)
    }
}

/// One SSH connection to a Mac; sessions are channels multiplexed over it.
/// Its state never changes after `connect`; NIO channels are thread-safe.
final class SSHConnection: @unchecked Sendable {
    private static let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    let host: MacHost
    private let channel: Channel

    private init(host: MacHost, channel: Channel) {
        self.host = host
        self.channel = channel
    }

    /// The last holder let go (a reconnect replaced it, or its `Connection`
    /// went away): hang up,
    /// which closes every session on it too.
    deinit { channel.close(promise: nil) }

    /// `softwareKeyPEM`: authenticate with this P-256 key instead of the
    /// phone's own (the end-to-end test's scratch key).
    static func connect(_ host: MacHost, softwareKeyPEM: String? = nil) async throws -> SSHConnection {
        let key = try softwareKeyPEM.map {
            NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(pemRepresentation: $0))
        } ?? Identity.privateKey()
        let recorder = ErrorRecorder()
        let bootstrap = ClientBootstrap(group: group)
            .channelInitializer { connected in
                connected.eventLoop.makeCompletedFuture {
                    try connected.pipeline.syncOperations.addHandlers([
                        NIOSSHHandler(
                            role: .client(.init(
                                userAuthDelegate: KeyAuth(user: host.user, key: key),
                                serverAuthDelegate: HostKeyCheck(hostPort: host.hostPort))),
                            allocator: connected.allocator, inboundChildChannelInitializer: nil),
                        recorder,
                    ])
                }
            }
            .connectTimeout(.seconds(10))
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
        let connected = try await bootstrap.connect(host: host.hostname, port: host.port).get()
        let connection = SSHConnection(host: host, channel: connected)
        // Authentication happens lazily, with the first channel: open a
        // throwaway one so a bad key or host key fails here, by name.
        do {
            let probe = try await connection.exec("true", pty: nil, onData: { _ in }, onExit: { _ in })
            probe.close()
        } catch {
            connected.close(promise: nil)
            throw recorder.error ?? error
        }
        return connection
    }

    var isActive: Bool { channel.isActive }

    struct Pty {
        var cols: Int
        var rows: Int
    }

    /// Run `command` in a session channel. `onData` and `onExit` are called
    /// on the main queue.
    func exec(
        _ command: String, pty: Pty?,
        onData: @escaping ([UInt8]) -> Void, onExit: @escaping (Int?) -> Void
    ) async throws -> SSHSession {
        let started = channel.eventLoop.makePromise(of: Void.self)
        let opened = channel.pipeline.handler(type: NIOSSHHandler.self).flatMap { ssh in
            let promise = self.channel.eventLoop.makePromise(of: Channel.self)
            ssh.createChannel(promise) { child, type in
                guard type == .session else {
                    return child.eventLoop.makeFailedFuture(SSHError.channel("not a session channel"))
                }
                return child.eventLoop.makeCompletedFuture {
                    try child.pipeline.syncOperations.addHandler(SessionHandler(
                        command: command, pty: pty, started: started,
                        onData: onData, onExit: onExit))
                }
            }
            return promise.futureResult
        }
        // A channel that never opens (a refused key, a dead connection)
        // never gets the handler that answers `started`.
        opened.whenFailure { started.fail($0) }
        let child = try await opened.get()
        try await started.futureResult.get()
        return SSHSession(channel: child)
    }

    func close() { channel.close(promise: nil) }
}

/// One running command (a pty for terminals).
final class SSHSession: @unchecked Sendable {
    private let channel: Channel

    fileprivate init(channel: Channel) { self.channel = channel }

    func write(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        let buf = channel.allocator.buffer(bytes: bytes)
        channel.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buf)), promise: nil)
    }

    func resize(cols: Int, rows: Int) {
        channel.triggerUserOutboundEvent(SSHChannelRequestEvent.WindowChangeRequest(
            terminalCharacterWidth: cols, terminalRowHeight: rows,
            terminalPixelWidth: 0, terminalPixelHeight: 0), promise: nil)
    }

    func close() { channel.close(promise: nil) }
}

private final class SessionHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    let command: String
    let pty: SSHConnection.Pty?
    let started: EventLoopPromise<Void>
    let onData: ([UInt8]) -> Void
    let onExit: (Int?) -> Void
    var exitStatus: Int?
    var answered = false

    init(command: String, pty: SSHConnection.Pty?, started: EventLoopPromise<Void>,
         onData: @escaping ([UInt8]) -> Void, onExit: @escaping (Int?) -> Void) {
        self.command = command
        self.pty = pty
        self.started = started
        self.onData = onData
        self.onExit = onExit
    }

    func handlerAdded(context: ChannelHandlerContext) {
        _ = context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true)
    }

    func channelActive(context: ChannelHandlerContext) {
        if let pty {
            context.triggerUserOutboundEvent(SSHChannelRequestEvent.PseudoTerminalRequest(
                wantReply: false, term: "xterm-256color",
                terminalCharacterWidth: pty.cols, terminalRowHeight: pty.rows,
                terminalPixelWidth: 0, terminalPixelHeight: 0,
                terminalModes: SSHTerminalModes([:])), promise: nil)
        }
        context.triggerUserOutboundEvent(
            SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true), promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let msg = unwrapInboundIn(data)
        guard case .byteBuffer(let buf) = msg.data, msg.type == .channel else { return }
        let bytes = Array(buf.readableBytesView)
        DispatchQueue.main.async { self.onData(bytes) }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case is ChannelSuccessEvent:
            if !answered { answered = true; started.succeed(()) }
        case is ChannelFailureEvent:
            if !answered {
                answered = true
                started.fail(SSHError.channel("the Mac refused to run: \(command)"))
            }
            context.close(promise: nil)
        case let status as SSHChannelRequestEvent.ExitStatus:
            exitStatus = status.exitStatus
        case ChannelEvent.inputClosed:
            context.close(promise: nil)
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        if !answered { answered = true; started.fail(SSHError.channel("the channel closed")) }
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !answered { answered = true; started.fail(SSHError.channel("the channel closed")) }
        let status = exitStatus
        DispatchQueue.main.async { self.onExit(status) }
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if !answered { answered = true; started.fail(error) }
        context.close(promise: nil)
    }
}

/// Collects one command's output for `SSHConnection.output`.
@MainActor
private final class OutputBox {
    let limit: Int
    var bytes: [UInt8] = []
    var session: SSHSession?
    var finished = false
    var cont: CheckedContinuation<(out: [UInt8], status: Int?), Error>?

    init(limit: Int) { self.limit = limit }

    func add(_ b: [UInt8]) {
        guard !finished else { return }
        bytes += b
        if bytes.count >= limit {
            bytes.removeSubrange(limit...)
            finish(nil)
        }
    }

    func finish(_ status: Int?) {
        guard !finished else { return }
        finished = true
        session?.close()
        cont?.resume(returning: (bytes, status))
        cont = nil
    }

    func fail(_ e: Error) {
        guard !finished else { return }
        finished = true
        cont?.resume(throwing: e)
        cont = nil
    }
}

extension SSHConnection {
    /// `command` for any login shell to hand to `/bin/sh`: in base64, in
    /// an environment variable `env` sets, and decoded by sh itself, so the
    /// login shell sees only plain words and a single-quoted string with no
    /// backslash or quote in it, which every shell (fish before 3.4, with no
    /// `$(…)`, included) passes on as it is.
    nonisolated static func underSh(_ command: String) -> String {
        "env TK_CMD=\(Data(command.utf8).base64EncodedString()) /bin/sh -c "
            + #"'eval "$(echo "$TK_CMD" | /usr/bin/base64 --decode)"'"#
    }

    /// Run `command` on the Mac and collect what it prints, up to `limit`
    /// bytes (the rest is cut off and the command hung up on), and its
    /// exit status. Cancelling the task hangs up on it too.
    ///
    /// `command` is sh, whatever the user's login shell (which is what sshd
    /// runs it with): fish, say, has no `{ …; }` or `for …; do`.
    @MainActor
    func output(_ command: String, limit: Int = 4 << 20) async throws -> (out: [UInt8], status: Int?) {
        let command = Self.underSh(command)
        let box = OutputBox(limit: limit)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                box.cont = cont
                Task { @MainActor in
                    do {
                        let s = try await self.exec(command, pty: nil,
                                                    onData: { box.add($0) }, onExit: { box.finish($0) })
                        box.session = s
                        if box.finished { s.close() }
                    } catch {
                        box.fail(error)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in box.finish(nil) }
        }
    }
}
