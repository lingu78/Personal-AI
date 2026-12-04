#if os(macOS)
import Foundation
import LocalAgentCore

/// Runs fixed JavaScript for Automation (JXA) scripts through `/usr/bin/osascript`.
///
/// The scripts are constants. Everything that comes from the model (search words, ids) is sent
/// as one JSON argument (`json:{…}`) and parsed inside the script, so it can never become code
/// (no AppleScript injection). The `json:` prefix also keeps osascript from reading an argument
/// that starts with `-` as an option. Output is JSON with non-ASCII characters escaped.
///
/// The scripts only read: they call no command that changes Mail or Notes (no `move`, `delete`,
/// `set`, `make` or `send`), and reading a message through scripting doesn't mark it as read.
enum AppleScripts {
    /// Shared helpers: argument parsing and ASCII-only JSON output.
    static let prelude = #"""
        function params(argv) { return JSON.parse(argv[0].slice(5)); }
        function out(value) {
          return JSON.stringify(value).replace(/[\u007f-￿]/g, function (c) {
            return '\\u' + ('0000' + c.charCodeAt(0).toString(16)).slice(-4);
          });
        }
        function iso(date) { return date ? date.toISOString() : null; }
        """#

    /// `{mailbox: "inbox"|"sent", days, limit, query?, unreadOnly}` →
    /// `[{id, subject, sender, date, read}]`, newest first.
    static let mailSearch = prelude + #"""
        function run(argv) {
          var p = params(argv);
          var Mail = Application('Mail');
          var box = p.mailbox === 'sent' ? Mail.sentMailbox : Mail.inbox;
          var cutoff = new Date(Date.now() - p.days * 86400000);
          var found = box.messages.whose({ dateReceived: { _greaterThan: cutoff } });
          // One Apple Event per property for all matches, instead of one per message.
          var ids = found.id(), subjects = found.subject(), senders = found.sender();
          var dates = found.dateReceived(), read = found.readStatus();
          var query = p.query ? p.query.toLowerCase() : null;
          var items = [];
          for (var i = 0; i < ids.length; i++) {
            if (p.unreadOnly && read[i]) continue;
            var subject = subjects[i] || '', sender = senders[i] || '';
            if (query && subject.toLowerCase().indexOf(query) < 0 && sender.toLowerCase().indexOf(query) < 0) continue;
            items.push({ id: p.mailbox + '-' + ids[i], subject: subject, sender: sender, date: iso(dates[i]), read: !!read[i] });
          }
          items.sort(function (a, b) { return a.date < b.date ? 1 : (a.date > b.date ? -1 : 0); });
          return out(items.slice(0, p.limit));
        }
        """#

    /// `{mailbox, id (number), maxChars}` → `{subject, sender, to, cc, date, body}`.
    static let mailRead = prelude + #"""
        function run(argv) {
          var p = params(argv);
          var Mail = Application('Mail');
          var box = p.mailbox === 'sent' ? Mail.sentMailbox : Mail.inbox;
          var matches = box.messages.whose({ id: p.id })();
          if (matches.length === 0) throw new Error('NOTFOUND');
          var m = matches[0];
          function people(list) {
            try {
              var names = list.name(), addresses = list.address();
              return addresses.map(function (a, i) { return names[i] ? names[i] + ' <' + a + '>' : a; });
            } catch (e) { return []; }
          }
          var body = '';
          try { body = m.content() || ''; } catch (e) {}
          return out({
            subject: m.subject() || '', sender: m.sender() || '', to: people(m.toRecipients), cc: people(m.ccRecipients),
            date: iso(m.dateReceived()), body: body.slice(0, p.maxChars)
          });
        }
        """#

    /// `{query?, limit}` → `[{id, title, modified, snippet}]`, most recently changed first.
    static let notesSearch = prelude + #"""
        function run(argv) {
          var p = params(argv);
          var Notes = Application('Notes');
          var ids, names, dates;
          if (p.query) {
            try {
              var found = Notes.notes.whose({ _or: [{ name: { _contains: p.query } }, { plaintext: { _contains: p.query } }] });
              ids = found.id(); names = found.name(); dates = found.modificationDate();
            } catch (e) {
              // Some Notes versions reject the combined filter: filter here instead.
              var all = Notes.notes, q = p.query.toLowerCase();
              var allIds = all.id(), allNames = all.name(), allDates = all.modificationDate(), texts = all.plaintext();
              ids = []; names = []; dates = [];
              for (var i = 0; i < allIds.length; i++) {
                if ((allNames[i] || '').toLowerCase().indexOf(q) >= 0 || (texts[i] || '').toLowerCase().indexOf(q) >= 0) {
                  ids.push(allIds[i]); names.push(allNames[i]); dates.push(allDates[i]);
                }
              }
            }
          } else {
            ids = Notes.notes.id(); names = Notes.notes.name(); dates = Notes.notes.modificationDate();
          }
          var items = ids.map(function (id, i) { return { id: id, title: names[i] || '', modified: dates[i] }; });
          items.sort(function (a, b) { return b.modified - a.modified; });
          return out(items.slice(0, p.limit).map(function (item) {
            var snippet = '';
            try { snippet = (Notes.notes.byId(item.id).plaintext() || '').slice(0, 300); } catch (e) {}
            return { id: item.id, title: item.title, modified: iso(item.modified), snippet: snippet };
          }));
        }
        """#

    /// `{id, maxChars}` → `{id, title, folder, modified, body}`.
    static let notesRead = prelude + #"""
        function run(argv) {
          var p = params(argv);
          var note = Application('Notes').notes.byId(p.id);
          var title;
          try { title = note.name(); } catch (e) { throw new Error('NOTFOUND'); }
          var folder = null;
          try { folder = note.container().name(); } catch (e) {}
          var body = '';
          try { body = note.plaintext() || ''; } catch (e) {}
          return out({ id: p.id, title: title || '', folder: folder, modified: iso(note.modificationDate()), body: body.slice(0, p.maxChars) });
        }
        """#

    /// Touches the app once so macOS shows its "allow Personal AI to control …" prompt.
    static let ping = #"""
        function run(argv) { var app = Application(JSON.parse(argv[0].slice(5)).app); app.name(); return 'ok'; }
        """#

    // MARK: - Running

    /// Runs `script` with `payload` and returns its standard output.
    static func run(
        _ script: String, payload: [String: Any], source: PersonalDataSource, timeout: TimeInterval
    ) async throws -> Data {
        let json = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-l", "JavaScript", "-e", script, "json:" + String(decoding: json, as: UTF8.self)]
        // Nothing from the app's environment is needed.
        process.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8", "HOME": NSHomeDirectory()]
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = FileHandle.nullDevice
        try process.run()

        let timedOut = TimeoutFlag()
        let watchdog = Task.detached {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            guard !Task.isCancelled, process.isRunning else { return }
            timedOut.set()
            process.terminate()
        }
        defer { watchdog.cancel() }

        // Read both pipes on their own threads so a full pipe can't block osascript.
        async let outData = readAll(output.fileHandleForReading)
        async let errorData = readAll(errors.fileHandleForReading)
        let status: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    process.waitUntilExit()
                    continuation.resume(returning: process.terminationStatus)
                }
            }
        } onCancel: {
            process.terminate()
        }
        let (stdout, stderr) = await (outData, errorData)
        try Task.checkCancellation()
        if timedOut.isSet { throw PersonalDataError.timedOut(source) }
        guard status == 0 else { throw error(from: String(decoding: stderr, as: UTF8.self), source: source) }
        return stdout
    }

    static func readAll(_ handle: FileHandle) async -> Data {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: (try? handle.readToEnd()) ?? Data())
            }
        }
    }

    /// Maps osascript's error text ("execution error: … (-1743)") to a `PersonalDataError`.
    static func error(from message: String, source: PersonalDataSource) -> PersonalDataError {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.contains("(-1743)") || text.contains("(-1744)") || text.contains("Not authorized") {
            return .accessDenied(source)
        }
        if text.contains("NOTFOUND") || text.contains("(-1728)") || text.contains("(-1719)") {
            return .notFound(source == .mail ? "The email" : "The note")
        }
        if text.contains("(-1712)") { return .timedOut(source) }
        if text.contains("(-600)") || text.contains("(-10814)") || text.contains("(-1708)") {
            return .unavailable(source, "the \(source.title) app could not be opened")
        }
        let detail = text.replacingOccurrences(of: "execution error: ", with: "")
        return .failed("\(source.title) could not be read: \(detail.prefix(300))")
    }
}

/// Set once from the watchdog task, read after the process exits.
final class TimeoutFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
#endif
