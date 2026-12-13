//
//  OpenClickyNotesFolder.swift
//  cursor-buddy
//
//  Access to one folder in Apple Notes, the folder named "OpenClicky".
//
//  macOS only knows all-or-nothing permission for controlling Notes, so the
//  limit to this one folder is enforced here: every script below is fixed,
//  addresses the folder by its stored ID, and checks before each change that
//  the note really sits in that folder. Nothing else in the app talks to
//  Notes, and the model never sends scripts of its own.
//

import Foundation

/// A note from the OpenClicky folder as shown to the model.
nonisolated struct OpenClickyFolderNote: Sendable {
    let id: String
    /// Plain text of the note, first line is its title. Cut short when long.
    let text: String
    /// True when `text` is the whole note.
    let isComplete: Bool
    /// Notes with pictures or files are only read, never changed, because
    /// rewriting their body would lose those attachments.
    let hasAttachments: Bool

    var canBeChanged: Bool { !hasAttachments && isComplete }
}

nonisolated enum OpenClickyNotesError: LocalizedError {
    case notAuthorized
    case noteOutsideFolder
    case noteCannotBeChanged
    case scriptFailed(String)

    var errorDescription: String? {
        switch self {
        case .notAuthorized:
            return "OpenClicky is not allowed to control Notes."
        case .noteOutsideFolder:
            return "That note is not in the OpenClicky folder."
        case .noteCannotBeChanged:
            return "That note has attachments or is too long to change safely."
        case .scriptFailed(let message):
            return message
        }
    }
}

nonisolated enum OpenClickyNotesFolder {
    static let folderName = "OpenClicky"
    static let folderIDDefaultsKey = "openClickyNotesFolderID"

    /// Longest note text handed to the model, and the most in total.
    private static let maximumCharactersPerNote = 4_000
    private static let maximumTotalCharacters = 24_000

    private static let fieldSeparator = "\u{1F}"
    private static let recordSeparator = "\u{1E}"

    // MARK: - Folder

    /// Returns the ID of the OpenClicky folder, creating it the first time.
    static func ensureFolderID() throws -> String {
        let storedID = UserDefaults.standard.string(forKey: folderIDDefaultsKey) ?? ""
        let script = """
        on run argv
            set storedID to item 1 of argv
            set folderName to item 2 of argv
            tell application "Notes"
                if storedID is not "" then
                    try
                        return id of folder id storedID
                    end try
                end if
                set targetAccount to default account
                try
                    return id of (first folder of targetAccount whose name is folderName)
                end try
                return id of (make new folder at targetAccount with properties {name:folderName})
            end tell
        end run
        """
        let folderID = try runScript(script, arguments: [storedID, folderName])
        guard !folderID.isEmpty else {
            throw OpenClickyNotesError.scriptFailed("Notes did not return the OpenClicky folder.")
        }
        UserDefaults.standard.set(folderID, forKey: folderIDDefaultsKey)
        return folderID
    }

    /// Reads every note directly inside the OpenClicky folder.
    static func listNotes(folderID: String) throws -> [OpenClickyFolderNote] {
        let script = """
        on run argv
            set folderID to item 1 of argv
            set fieldSeparator to character id 31
            set recordSeparator to character id 30
            set output to ""
            tell application "Notes"
                repeat with currentNote in notes of folder id folderID
                    set attachmentCount to count of attachments of currentNote
                    set output to output & (id of currentNote) & fieldSeparator & (attachmentCount as text) & fieldSeparator & (plaintext of currentNote) & recordSeparator
                end repeat
            end tell
            return output
        end run
        """
        let output = try runScript(script, arguments: [folderID])
        var remainingCharacters = maximumTotalCharacters
        return output
            .components(separatedBy: recordSeparator)
            .compactMap { record -> OpenClickyFolderNote? in
                let fields = record.components(separatedBy: fieldSeparator)
                guard fields.count >= 3 else { return nil }
                let id = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty else { return nil }
                let fullText = fields[2...].joined(separator: fieldSeparator)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let limit = max(0, min(maximumCharactersPerNote, remainingCharacters))
                let text = String(fullText.prefix(limit))
                remainingCharacters -= text.count
                return OpenClickyFolderNote(
                    id: id,
                    text: text,
                    isComplete: text.count == fullText.count,
                    hasAttachments: (Int(fields[1].trimmingCharacters(in: .whitespaces)) ?? 0) > 0
                )
            }
    }

    // MARK: - Changes

    /// Creates a note in the folder and returns its ID.
    @discardableResult
    static func createNote(folderID: String, text: String) throws -> String {
        let script = """
        on run argv
            set folderID to item 1 of argv
            set noteBody to item 2 of argv
            tell application "Notes"
                set newNote to make new note at folder id folderID with properties {body:noteBody}
                return id of newNote
            end tell
        end run
        """
        return try runScript(script, arguments: [folderID, htmlBody(for: text, startsWithTitle: true)])
    }

    /// Brings Notes to the front with one note of the folder open, or with
    /// the folder itself when `noteID` is nil.
    static func show(folderID: String, noteID: String?) throws {
        let script = """
        on run argv
            set folderID to item 1 of argv
            set noteID to item 2 of argv
            tell application "Notes"
                if noteID is "" then
                    show folder id folderID
                else
                    if (id of every note of folder id folderID) does not contain noteID then return "outside"
                    show note id noteID
                end if
                activate
            end tell
            return "ok"
        end run
        """
        let result = try runScript(script, arguments: [folderID, noteID ?? ""])
        if result == "outside" { throw OpenClickyNotesError.noteOutsideFolder }
    }

    static func replaceNote(folderID: String, noteID: String, text: String) throws {
        try changeNote(
            folderID: folderID,
            noteID: noteID,
            change: "set body of targetNote to noteBody",
            body: htmlBody(for: text, startsWithTitle: true)
        )
    }

    static func appendToNote(folderID: String, noteID: String, text: String) throws {
        try changeNote(
            folderID: folderID,
            noteID: noteID,
            change: "set body of targetNote to (body of targetNote) & noteBody",
            body: htmlBody(for: text, startsWithTitle: false)
        )
    }

    /// Moves the note to "Recently Deleted" in Notes, where it can still be
    /// restored for a while.
    static func deleteNote(folderID: String, noteID: String) throws {
        try changeNote(folderID: folderID, noteID: noteID, change: "delete targetNote", body: "")
    }

    /// Runs one fixed change on a note after checking that it is inside the
    /// OpenClicky folder and safe to change. Membership is checked against the
    /// folder's own note list, because Notes cannot always report a note's
    /// `container` (error -1728).
    private static func changeNote(folderID: String, noteID: String, change: String, body: String) throws {
        let script = """
        on run argv
            set folderID to item 1 of argv
            set noteID to item 2 of argv
            set noteBody to item 3 of argv
            tell application "Notes"
                if (id of every note of folder id folderID) does not contain noteID then return "outside"
                set targetNote to note id noteID
                if (count of attachments of targetNote) > 0 then return "attachments"
                \(change)
            end tell
            return "ok"
        end run
        """
        let result = try runScript(script, arguments: [folderID, noteID, body])
        switch result {
        case "ok": return
        case "outside": throw OpenClickyNotesError.noteOutsideFolder
        case "attachments": throw OpenClickyNotesError.noteCannotBeChanged
        default: throw OpenClickyNotesError.scriptFailed("Notes returned an unexpected answer.")
        }
    }

    // MARK: - Helpers

    /// Notes stores note bodies as HTML; its first line becomes the title.
    private static func htmlBody(for text: String, startsWithTitle: Bool) -> String {
        let lines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        return lines.enumerated().map { index, line in
            let escaped = line
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            if escaped.trimmingCharacters(in: .whitespaces).isEmpty {
                return "<div><br></div>"
            }
            if startsWithTitle && index == 0 {
                return "<div><h1>\(escaped)</h1></div>"
            }
            return "<div>\(escaped)</div>"
        }
        .joined()
    }

    /// Runs a script through osascript. Values are passed as arguments, never
    /// pasted into the script text, so note content cannot change the script.
    private static func runScript(_ script: String, arguments: [String]) throws -> String {
        let process = Process()
        let inputPipe = Pipe()
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-"] + arguments
        process.standardInput = inputPipe
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        do {
            try process.run()
        } catch {
            throw OpenClickyNotesError.scriptFailed(error.localizedDescription)
        }
        inputPipe.fileHandleForWriting.write(Data(script.utf8))
        try? inputPipe.fileHandleForWriting.close()

        let outputData = outputPipe.fileHandleForReading.readDataToEndOfFile()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let output = String(data: outputData, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard process.terminationStatus == 0 else {
            let errorOutput = String(data: errorData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if errorOutput.contains("-1743") || errorOutput.localizedCaseInsensitiveContains("not authorized") {
                throw OpenClickyNotesError.notAuthorized
            }
            throw OpenClickyNotesError.scriptFailed(errorOutput.isEmpty ? "Notes script failed." : errorOutput)
        }
        return output
    }
}
