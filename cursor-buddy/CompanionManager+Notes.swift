//
//  CompanionManager+Notes.swift
//  cursor-buddy
//
//  Notes requests take two turns. In the first, the model only answers with
//  [NOTES:open]. OpenClicky then reads its own folder in Apple Notes and asks
//  again with that folder's notes in a message starting with "[notes]". The
//  second reply speaks one short sentence and ends with action blocks such
//  as [NOTE_APPEND:2] ... [/NOTE], which OpenClicky carries out. The model
//  only ever sees and names notes from that one folder.
//

import Foundation

extension CompanionManager {
    static let notesFollowUpPrefix = "[notes]"

    /// One change the model asked for, with notes named by their number in
    /// the list it was shown.
    nonisolated enum NoteAction: Sendable {
        case create(text: String)
        case append(noteNumber: Int, text: String)
        case replace(noteNumber: Int, text: String)
        case delete(noteNumber: Int)
        case show(ShowTarget)
    }

    nonisolated enum ShowTarget: Sendable {
        case note(Int)
        /// The note created earlier in the same reply.
        case newNote
        case folder
    }

    static let notesPrompt = """

    apple notes:
    OpenClicky can use exactly one folder in the user's Apple Notes app, the folder named "OpenClicky". it cannot see or change any other note. when the user wants to write something down, make a new note, add to a note, read what is in their notes, see a note in the Notes app, or change or delete one of them, and also when they say yes after you offered to show a note, reply with only the private tag [NOTES:open] and nothing else: no words and no POINT tag. OpenClicky then opens that folder and sends you its notes in a follow-up message that starts with "[notes]". never say a note was written or read before that follow-up arrives.
    """

    /// True when the first-turn reply asks OpenClicky to open the folder.
    static func responseRequestsNotesAccess(_ responseText: String) -> Bool {
        responseText.range(of: "[NOTES:", options: .caseInsensitive) != nil
    }

    /// The spoken part of a reply: everything before the first note action
    /// block. Action blocks always come last, so this text only ever grows
    /// while a reply streams in.
    static func textBeforeNoteActions(_ text: String) -> String {
        guard let range = text.range(of: "[NOTE_") else { return text }
        return String(text[..<range.lowerBound])
    }

    static func parseNoteActions(from text: String) -> [NoteAction] {
        let pattern = #"\[NOTE_(CREATE|APPEND|REPLACE|DELETE|SHOW)(?::\s*(\d+|new|folder))?\]\s*(.*?)\s*\[/NOTE\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
            return []
        }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        return matches.compactMap { match -> NoteAction? in
            guard let kindRange = Range(match.range(at: 1), in: text) else { return nil }
            let noteReference = Range(match.range(at: 2), in: text).map { String(text[$0]) }
            let noteNumber = noteReference.flatMap { Int($0) }
            let body = Range(match.range(at: 3), in: text).map { String(text[$0]) } ?? ""
            switch text[kindRange] {
            case "CREATE":
                return body.isEmpty ? nil : .create(text: body)
            case "APPEND":
                guard let noteNumber, !body.isEmpty else { return nil }
                return .append(noteNumber: noteNumber, text: body)
            case "REPLACE":
                guard let noteNumber, !body.isEmpty else { return nil }
                return .replace(noteNumber: noteNumber, text: body)
            case "DELETE":
                guard let noteNumber else { return nil }
                return .delete(noteNumber: noteNumber)
            case "SHOW":
                switch noteReference {
                case "new"?: return .show(.newNote)
                case "folder"?, nil: return .show(.folder)
                default: return noteNumber.map { .show(.note($0)) }
                }
            default:
                return nil
            }
        }
    }

    /// The user's own words for a request, without the notes contents that
    /// the second turn carries. Used for history, memory and logs.
    func userFacingTranscript(_ transcript: String) -> String {
        guard transcript.hasPrefix(Self.notesFollowUpPrefix) else { return transcript }
        return notesFollowUpUserRequest ?? "Apple Notes request"
    }

    /// Reads the OpenClicky folder and asks the model again with its notes.
    func startNotesFollowUp(userRequest: String) {
        Task { [weak self] in
            let loaded: Result<(String, [OpenClickyFolderNote]), Error> = await Task.detached {
                do {
                    let folderID = try OpenClickyNotesFolder.ensureFolderID()
                    let notes = try OpenClickyNotesFolder.listNotes(folderID: folderID)
                    return .success((folderID, notes))
                } catch {
                    return .failure(error)
                }
            }.value

            guard let self else { return }
            switch loaded {
            case .failure(let error):
                self.logNotesEvent("notes.open_failed", fields: ["error": error.localizedDescription])
                self.speakShortSystemResponse(Self.notesFailureMessage(for: error))
            case .success(let (folderID, notes)):
                guard !self.buddyDictationManager.isDictationInProgress else { return }
                self.notesFollowUpFolderID = folderID
                self.notesFollowUpNotes = Dictionary(
                    uniqueKeysWithValues: notes.enumerated().map { ($0.offset + 1, $0.element) }
                )
                self.notesFollowUpUserRequest = userRequest
                self.logNotesEvent("notes.opened", fields: ["noteCount": notes.count])

                let prompt = Self.notesFollowUpPrompt(userRequest: userRequest, notes: notes)
                let requestTiming = self.beginRequestTiming(source: "notes_follow_up", text: userRequest)
                self.activeRequestTiming = requestTiming
                self.sendTranscriptToClaudeWithScreenshot(transcript: prompt)
                self.activeRequestTiming = nil
            }
        }
    }

    /// Carries out the action blocks of a second-turn reply. Returns a short
    /// message for the user when something could not be done.
    func performNoteActions(from responseText: String) async -> String? {
        let actions = Self.parseNoteActions(from: responseText)
        guard !actions.isEmpty else { return nil }
        guard let folderID = notesFollowUpFolderID else {
            return Self.notesFailureMessage(for: OpenClickyNotesError.scriptFailed("no folder"))
        }
        let notesByNumber = notesFollowUpNotes

        let failure: Error? = await Task.detached {
            do {
                var createdNoteID: String?
                for action in actions {
                    switch action {
                    case .create(let text):
                        createdNoteID = try OpenClickyNotesFolder.createNote(folderID: folderID, text: text)
                    case .append(let number, let text):
                        guard let note = notesByNumber[number] else { throw OpenClickyNotesError.noteOutsideFolder }
                        guard !note.hasAttachments else { throw OpenClickyNotesError.noteCannotBeChanged }
                        try OpenClickyNotesFolder.appendToNote(folderID: folderID, noteID: note.id, text: text)
                    case .replace(let number, let text):
                        guard let note = notesByNumber[number] else { throw OpenClickyNotesError.noteOutsideFolder }
                        guard note.canBeChanged else { throw OpenClickyNotesError.noteCannotBeChanged }
                        try OpenClickyNotesFolder.replaceNote(folderID: folderID, noteID: note.id, text: text)
                    case .delete(let number):
                        guard let note = notesByNumber[number] else { throw OpenClickyNotesError.noteOutsideFolder }
                        try OpenClickyNotesFolder.deleteNote(folderID: folderID, noteID: note.id)
                    case .show(let target):
                        let noteID: String?
                        switch target {
                        case .note(let number): noteID = notesByNumber[number]?.id
                        case .newNote: noteID = createdNoteID
                        case .folder: noteID = nil
                        }
                        // The changes are done at this point; if the note
                        // itself cannot be shown, the folder is good enough.
                        do {
                            try OpenClickyNotesFolder.show(folderID: folderID, noteID: noteID)
                        } catch {
                            try? OpenClickyNotesFolder.show(folderID: folderID, noteID: nil)
                        }
                    }
                }
                return nil
            } catch {
                return error
            }
        }.value

        logNotesEvent(
            failure == nil ? "notes.actions_done" : "notes.actions_failed",
            fields: [
                "actionCount": actions.count,
                "error": failure?.localizedDescription ?? ""
            ]
        )
        return failure.map { Self.notesFailureMessage(for: $0) }
    }

    /// Clears what the second turn knew about the folder.
    func clearNotesFollowUp() {
        notesFollowUpFolderID = nil
        notesFollowUpNotes = [:]
        notesFollowUpUserRequest = nil
    }

    private static func notesFollowUpPrompt(userRequest: String, notes: [OpenClickyFolderNote]) -> String {
        let noteList: String
        if notes.isEmpty {
            noteList = "The folder is empty."
        } else {
            noteList = notes.enumerated().map { index, note in
                var flags: [String] = []
                if note.hasAttachments {
                    flags.append("has pictures or files: read only, never APPEND, REPLACE or change it")
                } else if !note.isComplete {
                    flags.append("too long to show in full: only APPEND to it, never REPLACE it")
                }
                let flagLine = flags.isEmpty ? "" : "(\(flags.joined(separator: "; ")))\n"
                return "--- note \(index + 1) ---\n\(flagLine)\(note.text)\n--- end of note \(index + 1) ---"
            }
            .joined(separator: "\n\n")
        }

        return """
        \(notesFollowUpPrefix) The user asked: "\(userRequest)"

        You now have the user's Apple Notes folder "OpenClicky" open. It is the only folder you can see or change. Its notes, first line of each is the title:

        \(noteList)

        Do what the user asked. Start with one or two short sentences in the user's language that answer the question or say what you did, then [POINT:none]. If something has to be written, add action blocks after that, as the very last part of your reply:

        [NOTE_CREATE]
        title of the new note
        further lines
        [/NOTE]

        [NOTE_APPEND:2]
        lines to add at the end of note 2
        [/NOTE]

        [NOTE_REPLACE:2]
        the complete new text of note 2, title line first, keeping everything that should stay
        [/NOTE]

        [NOTE_DELETE:2]
        [/NOTE]

        [NOTE_SHOW:2]
        [/NOTE]
        (opens the Notes app with note 2 in front. [NOTE_SHOW:new] opens the note created in this reply, [NOTE_SHOW:folder] opens the whole folder. Put SHOW after the change it belongs to.)

        Rules: write plain text, one item per line, "- " in front of list items. To add something, use APPEND. Use REPLACE only when existing text has to change or be removed. Use DELETE only when the user clearly asks to delete a whole note. When the user means an existing note, use the matching one from the list; when none fits, create a new one. For questions about the notes, just answer from the text above and add no change blocks.

        Showing notes: decide from the context whether the user wants to see the result. Open the note with SHOW when they ask to see, open or show it, when you created or changed a longer note or list they will probably want to look over, or when an answer would be too long to say in a sentence or two. Do not open anything for a quick small addition such as one item on a list; there you may instead end your sentence with a short offer such as "soll ich sie dir zeigen?". If the user says yes to such an offer, just show the note. Never read the blocks aloud or mention them, and never put anything after the last block.
        """
    }

    private static func notesFailureMessage(for error: Error) -> String {
        let german = Locale.preferredLanguages.first?.lowercased().hasPrefix("de") ?? false
        switch error as? OpenClickyNotesError {
        case .notAuthorized:
            return german
                ? "Ich darf die Notizen-App noch nicht steuern. Bitte erlaube es in den Systemeinstellungen unter Datenschutz, Automation."
                : "I'm not allowed to control Notes yet. Please allow it in System Settings under Privacy, Automation."
        case .noteCannotBeChanged:
            return german
                ? "Diese Notiz hat Bilder oder ist sehr lang, deshalb ändere ich sie nicht."
                : "That note has pictures or is very long, so I won't change it."
        default:
            return german
                ? "Das hat mit den Notizen leider nicht geklappt."
                : "Sorry, that didn't work in Notes."
        }
    }

    private func logNotesEvent(_ event: String, fields: [String: Any]) {
        OpenClickyMessageLogStore.shared.append(
            lane: "voice",
            direction: "internal",
            event: event,
            fields: fields
        )
    }
}
