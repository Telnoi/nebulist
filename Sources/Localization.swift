// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// This program is free software: you can redistribute it and/or modify it under the terms of the
// GNU General Public License as published by the Free Software Foundation, either version 3 of the
// License, or (at your option) any later version. This program is distributed WITHOUT ANY WARRANTY.
// See the LICENSE file or <https://www.gnu.org/licenses/>.

import SwiftUI

// MARK: - Interface language (English, German), switched at once
//
// The texts in the code are English and stay the keys: settings, help texts and the glossary are looked up
// by them, and the log stays English. What is shown goes through `LS`, which returns the German text when
// German is chosen. Placeholders {0}, {1} … take the values of a text with parts that change.

enum AppLanguage: String, CaseIterable, Identifiable {
    case system, english = "en", german = "de"
    var id: String { rawValue }

    /// The name shown in the switch (each in its own language, so it can always be found).
    var name: String {
        switch self {
        case .system: return LS("Same as macOS")
        case .english: return "English"
        case .german: return "Deutsch"
        }
    }

    var short: String {
        switch self {
        case .system: return Lang.isGerman ? "DE" : "EN"
        case .english: return "EN"
        case .german: return "DE"
        }
    }
}

final class Lang: ObservableObject {
    static let shared = Lang()
    private static let key = "appLanguage"
    private static let lock = NSLock()
    private static var german = false

    @Published var choice: AppLanguage {
        didSet {
            UserDefaults.standard.set(choice.rawValue, forKey: Self.key)
            Self.setGerman(Self.resolve(choice))
        }
    }

    private init() {
        let c = AppLanguage(rawValue: UserDefaults.standard.string(forKey: Self.key) ?? "") ?? .system
        choice = c
        Self.setGerman(Self.resolve(c))
    }

    private static func resolve(_ c: AppLanguage) -> Bool {
        switch c {
        case .german: return true
        case .english: return false
        case .system: return (Locale.preferredLanguages.first ?? "en").lowercased().hasPrefix("de")
        }
    }

    private static func setGerman(_ v: Bool) { lock.lock(); german = v; lock.unlock() }

    /// German is shown (read from any thread).
    static var isGerman: Bool { lock.lock(); defer { lock.unlock() }; return german }

    var locale: Locale { Locale(identifier: Self.isGerman ? "de_DE" : "en_GB") }
}

/// The text to show for an English text (the German one when German is chosen), with {0}, {1} … filled in.
func LS(_ s: String, _ args: Any...) -> String { localized(s, args) }

private func localized(_ s: String, _ args: [Any]) -> String {
    var t: String
    if Lang.isGerman, let g = GermanTexts.table[s] { t = g }
    else { t = American.spelling(s) }        // English in American spelling (the texts are written British)
    for (i, a) in args.enumerated() { t = t.replacingOccurrences(of: "{\(i)}", with: "\(a)") }
    return t
}

/// Redraws a window's content when the language changes (every text is looked up again).
struct LanguageRoot: ViewModifier {
    @ObservedObject private var lang = Lang.shared
    func body(content: Content) -> some View {
        content
            .id(lang.choice)
            .environment(\.locale, lang.locale)
    }
}

extension View {
    func languageRoot() -> some View { modifier(LanguageRoot()) }
}

/// The language switch: a small menu with the language's code (next to the sidebar button).
struct LanguageMenu: View {
    @ObservedObject private var lang = Lang.shared
    var body: some View {
        Menu {
            ForEach(AppLanguage.allCases) { l in
                Button {
                    lang.choice = l
                } label: {
                    if l == lang.choice { Label(l.name, systemImage: "checkmark") } else { Text(l.name) }
                }
            }
        } label: {
            Label(lang.choice.short, systemImage: "globe")
                .labelStyle(.titleAndIcon)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help(LS("Language of Nebulist"))
    }
}

/// The language switch for Settings.
struct LanguagePicker: View {
    @ObservedObject private var lang = Lang.shared
    var body: some View {
        Picker(LS("Language"), selection: $lang.choice) {
            ForEach(AppLanguage.allCases) { Text($0.name).tag($0) }
        }
    }
}
