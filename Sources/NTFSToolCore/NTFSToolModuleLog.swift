// Copyright © 2019-2026 NTFSTool.
// SPDX-License-Identifier: MIT
// NTFSToolModuleLog.swift
//
// The FSKit module and the app are separate sandboxed processes. The module
// writes what it did to a small event log in the shared App Group container
// (see NTFSToolEventLog.swift); the app reads that log to explain why the
// module mounted a volume read-only.

import Foundation

/// Reads facts back from the module's event log.
public enum ModuleLog {
    /// What the module recorded when it mounted a volume.
    public struct Load: Equatable {
        /// The safety check result, for example `"clean"` or `"volume_dirty"`.
        public var preflight: String?
        /// True if the module opened the volume read-only.
        public var readOnly: Bool

        public init(preflight: String?, readOnly: Bool) {
            self.preflight = preflight
            self.readOnly = readOnly
        }
    }

    /// The most recent successful mount of `bsd`.
    ///
    /// Only the newest `load` event counts: BSD names such as `disk4s1` are
    /// reused, so an older line may describe a different drive.
    /// - Parameter log: JSON lines, as returned by `EventLog.tail(maxBytes:)`.
    public static func lastLoad(bsd: String, in log: String) -> Load? {
        for line in log.split(separator: "\n").reversed() {
            guard line.contains("\"load\""),   // cheap filter: only parse the few lines that matter
                  let row = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  row["ev"] as? String == "load", row["bsd"] as? String == bsd, row["ok"] as? Bool == true else { continue }
            return Load(preflight: row["preflight"] as? String, readOnly: row["ro"] as? Bool ?? false)
        }
        return nil
    }
}
