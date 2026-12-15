import Foundation

public enum ConfigurationError: Error, Equatable, Sendable {
    case unknownAgent(String)
    case noConfigurationTarget(String)
    case transactionFailed(String)
    /// A file the runtime would have to replace or delete exists, but was not
    /// written by it. Carries the path. Refusing beats clobbering somebody
    /// else's file — see `ExtensionFileConfigurator`.
    case foreignFile(String)
}

public struct ConfigurationOutcome: Sendable, Equatable {
    public let record: IntegrationRecord
    /// Files that actually changed. Empty means the call was a no-op.
    public let changedFiles: [String]
    public let backupURLs: [String]

    public var didChange: Bool { !changedFiles.isEmpty }
}

/// Installs and removes the hook lines that let an agent reach the bridge.
///
/// Record-driven and stateless: everything needed to undo an install travels
/// in the `IntegrationRecord`, so uninstall works even if the runtime has since
/// moved to a different path.
public protocol AgentConfigurator: Sendable {
    var agentID: String { get }

    /// Configuration files this configurator would touch. Used for inspection.
    func configurationTargets() -> [URL]

    /// Whether the recorded entries are actually present in the files.
    func entriesPresent(in record: IntegrationRecord) -> Bool

    /// Installs hooks, given an optional previous record to replace.
    /// Must be idempotent: running it twice must not duplicate anything.
    func configure(shimPath: String, replacing previous: IntegrationRecord?, now: Date) throws -> ConfigurationOutcome

    /// Removes exactly the entries in the record, leaving everything else.
    func uninstall(_ record: IntegrationRecord, now: Date) throws -> ConfigurationOutcome

    /// Drops hook entries an earlier version wrote that this one no longer
    /// installs, and returns nil when there is nothing to drop.
    ///
    /// A migration rather than a cleanup. A line the runtime itself wrote stops
    /// being merely useless and starts being harmful when the agent's contract
    /// changes underneath it — Antigravity's `PreToolUse`, whose result must
    /// carry a decision, denied every tool call once the runtime's observer
    /// answer was read as one. Nobody would suspect a config they set up weeks
    /// ago, so the runtime repairs it itself, touching only lines it recorded
    /// and only while the file still holds exactly what was recorded.
    func removeObsoleteEntries(
        _ record: IntegrationRecord,
        now: Date
    ) throws -> ConfigurationOutcome?
}

public extension AgentConfigurator {
    /// Nothing to migrate unless a configurator says otherwise: entries an
    /// agent's `events` no longer list are, for everyone but Antigravity so
    /// far, inert.
    func removeObsoleteEntries(
        _ record: IntegrationRecord,
        now: Date
    ) throws -> ConfigurationOutcome? { nil }
}

/// Shared implementation for agents whose hook configuration is a JSON object
/// shaped `hooks.<Event>: [{ matcher, hooks: [{ type, command, timeout }] }]`.
///
/// Claude Code uses this shape, and Grok documents its schema as matching it.
/// Keeping one implementation means adding a similarly-shaped agent is a
/// configuration entry, not new code.
public struct JSONHookConfigurator: AgentConfigurator {

    public let agentID: String
    public let configURL: URL
    /// Hook events to install.
    public let events: [String]
    public let timeoutSeconds: Int
    /// Per-event overrides for `timeoutSeconds`.
    ///
    /// Some agents cap individual events below the generic timeout. Codex
    /// clamps its closing hooks (`SessionEnd`, `Interrupt`) at three seconds
    /// and prints a warning on every fire when configured higher, so those
    /// events need their own value rather than the shared default.
    public let timeoutOverrides: [String: Int]
    private let transaction: ConfigTransaction

    public init(
        agentID: String,
        configURL: URL,
        events: [String],
        transaction: ConfigTransaction,
        timeoutSeconds: Int = 5,
        timeoutOverrides: [String: Int] = [:]
    ) {
        self.agentID = agentID
        self.configURL = configURL
        self.events = events
        self.transaction = transaction
        self.timeoutSeconds = timeoutSeconds
        self.timeoutOverrides = timeoutOverrides
    }

    /// The timeout to write for one event.
    public func timeoutSeconds(for event: String) -> Int {
        timeoutOverrides[event] ?? timeoutSeconds
    }

    public func configurationTargets() -> [URL] { [configURL] }

    public static func command(shimPath: String, agentID: String, event: String) -> String {
        "\(shellQuoted(shimPath)) --agent \(agentID) --event \(event)"
    }

    /// Matches the shell quoting hook setup uses, so the same path produces
    /// the same string in both places and idempotency holds across them.
    private static func shellQuoted(_ path: String) -> String {
        HookSetup.shellQuoted(path)
    }

    // MARK: - Reading

    /// Every command currently registered for our events, whoever wrote it.
    public func existingCommands() -> [String: [String]] {
        guard let data = try? Data(contentsOf: configURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hooks = root["hooks"] as? [String: Any]
        else { return [:] }

        var result: [String: [String]] = [:]
        for (event, value) in hooks {
            let entries = value as? [[String: Any]] ?? []
            let commands = entries.flatMap { entry -> [String] in
                (entry["hooks"] as? [[String: Any]] ?? []).compactMap { $0["command"] as? String }
            }
            // Flat form: the event maps straight to a list of hook objects.
            let flat = entries.compactMap { $0["command"] as? String }
            result[event] = commands + flat
        }
        return result
    }

    public func entriesPresent(in record: IntegrationRecord) -> Bool {
        let present = existingCommands()
        return record.entries.allSatisfy { entry in
            present[entry.event]?.contains(entry.command) == true
        }
    }

    // MARK: - Migration

    /// Lowers timeouts on recorded hooks that an earlier version wrote above
    /// this configurator's per-event cap.
    ///
    /// Only commands named in the record are touched, and only when their
    /// timeout is above the configured value — a smaller value may be a
    /// deliberate user choice. Other hooks and unrelated settings stay as-is.
    public func removeObsoleteEntries(
        _ record: IntegrationRecord,
        now: Date
    ) throws -> ConfigurationOutcome? {
        guard !timeoutOverrides.isEmpty else { return nil }

        let ours = Set(record.entries.map(\.command))
        let outcome = try transaction.perform(on: configURL) { object in
            guard var hooks = object["hooks"] as? [String: Any] else { return }

            for (event, value) in hooks {
                guard let desired = timeoutOverrides[event],
                      var entries = value as? [[String: Any]] else { continue }
                for entryIndex in entries.indices {
                    guard var inner = entries[entryIndex]["hooks"] as? [[String: Any]]
                    else { continue }
                    var changed = false
                    for hookIndex in inner.indices {
                        guard let command = inner[hookIndex]["command"] as? String,
                              ours.contains(command),
                              let current = inner[hookIndex]["timeout"] as? Int,
                              current > desired
                        else { continue }
                        inner[hookIndex]["timeout"] = desired
                        changed = true
                    }
                    if changed { entries[entryIndex]["hooks"] = inner }
                }
                hooks[event] = entries
            }

            object["hooks"] = hooks
        }

        guard outcome.didChange else { return nil }

        var updated = record
        updated.lastValidatedAt = now
        return ConfigurationOutcome(
            record: updated,
            changedFiles: [configURL.path],
            backupURLs: outcome.backupURL.map { [$0.path] } ?? []
        )
    }

    // MARK: - Configure

    public func configure(
        shimPath: String,
        replacing previous: IntegrationRecord?,
        now: Date
    ) throws -> ConfigurationOutcome {

        var entries: [WrittenEntry] = []
        var changedFiles: [String] = []
        var backups: [String] = []

        // Remove any stale entries first so a moved shim does not leave the
        // old path behind calling a binary that is no longer there.
        let staleCommands = Set(
            (previous?.entries ?? [])
                .filter { $0.command != Self.command(shimPath: shimPath, agentID: agentID, event: $0.event) }
                .map(\.command)
        )

        let outcome = try transaction.perform(on: configURL) { object in
            var hooks = object["hooks"] as? [String: Any] ?? [:]

            for event in events {
                var hookEntries = hooks[event] as? [[String: Any]] ?? []

                if !staleCommands.isEmpty {
                    hookEntries = hookEntries.compactMap { entry in
                        var entry = entry
                        var inner = entry["hooks"] as? [[String: Any]] ?? []
                        inner.removeAll { staleCommands.contains($0["command"] as? String ?? "") }
                        // An entry whose inner hooks we removed entirely was ours.
                        if inner.isEmpty && entry["hooks"] != nil { return nil }
                        entry["hooks"] = inner
                        return entry
                    }
                }

                let command = Self.command(shimPath: shimPath, agentID: agentID, event: event)
                let desiredTimeout = timeoutSeconds(for: event)
                let alreadyThere = hookEntries.contains { entry in
                    (entry["hooks"] as? [[String: Any]] ?? [])
                        .contains { $0["command"] as? String == command }
                }
                if alreadyThere {
                    // Keep the entry we wrote at the current timeout. Older
                    // installs wrote the shared default everywhere, and
                    // rewriting this one in place repairs it on Configure
                    // instead of leaving a clamped timeout behind.
                    for entryIndex in hookEntries.indices {
                        guard var inner = hookEntries[entryIndex]["hooks"] as? [[String: Any]]
                        else { continue }
                        var changed = false
                        for hookIndex in inner.indices
                        where inner[hookIndex]["command"] as? String == command {
                            if inner[hookIndex]["timeout"] as? Int != desiredTimeout {
                                inner[hookIndex]["timeout"] = desiredTimeout
                                changed = true
                            }
                        }
                        if changed { hookEntries[entryIndex]["hooks"] = inner }
                    }
                } else {
                    hookEntries.append([
                        "matcher": "*",
                        "hooks": [[
                            "type": "command",
                            "command": command,
                            "timeout": desiredTimeout,
                        ]],
                    ])
                }
                hooks[event] = hookEntries
                entries.append(WrittenEntry(file: configURL.path, event: event, command: command))
            }

            object["hooks"] = hooks
        }

        if outcome.didChange { changedFiles.append(configURL.path) }
        if let backup = outcome.backupURL { backups.append(backup.path) }

        let record = IntegrationRecord(
            agentID: agentID,
            status: .configured,
            configuredAt: previous?.configuredAt ?? now,
            lastValidatedAt: now,
            shimPath: shimPath,
            entries: entries
        )
        return ConfigurationOutcome(record: record, changedFiles: changedFiles, backupURLs: backups)
    }

    // MARK: - Uninstall

    public func uninstall(_ record: IntegrationRecord, now: Date) throws -> ConfigurationOutcome {
        // Match only on what we recorded. Anything else in the file belongs to
        // the user, or to another tool, and is not ours to remove.
        let ours = Set(record.entries.map(\.command))

        var removed: [WrittenEntry] = []
        let outcome = try transaction.perform(on: configURL) { object in
            guard var hooks = object["hooks"] as? [String: Any] else { return }

            for (event, value) in hooks {
                guard var entries = value as? [[String: Any]] else { continue }
                let before = entries.count

                entries = entries.compactMap { entry in
                    var entry = entry
                    var inner = entry["hooks"] as? [[String: Any]] ?? []
                    let originalInner = inner
                    inner.removeAll { ours.contains($0["command"] as? String ?? "") }

                    if inner.isEmpty && !originalInner.isEmpty {
                        // The whole entry was ours.
                        return nil
                    }
                    entry["hooks"] = inner
                    return entry
                }

                if entries.count != before {
                    removed.append(contentsOf: record.entries.filter { $0.event == event })
                }

                // Leaving `"PreToolUse": []` behind would be residue we
                // invented: the key did not exist before, and an empty hook
                // list means nothing to the agent.
                if entries.isEmpty {
                    hooks.removeValue(forKey: event)
                } else {
                    hooks[event] = entries
                }
            }

            // Same reasoning one level up.
            if hooks.isEmpty {
                object.removeValue(forKey: "hooks")
            } else {
                object["hooks"] = hooks
            }
        }

        var changedFiles: [String] = []
        var backups: [String] = []
        if outcome.didChange { changedFiles.append(configURL.path) }
        if let backup = outcome.backupURL { backups.append(backup.path) }

        let updated = IntegrationRecord(
            agentID: agentID,
            status: .notConfigured,
            configuredAt: record.configuredAt,
            lastValidatedAt: now,
            shimPath: record.shimPath,
            entries: []
        )
        return ConfigurationOutcome(record: updated, changedFiles: changedFiles, backupURLs: backups)
    }
}
