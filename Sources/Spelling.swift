// Nebulist — American spelling for the English texts.
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later
//
// The texts in the code are written in British spelling, and some of them are also stored values (in
// projects, recipes and settings) that must stay as they are. So the spelling is changed where a text is
// shown: every English text goes through `American.spelling` (via LS), which turns "colour" into "color",
// "neighbouring" into "neighboring", "normalise" into "normalize" and so on.

import Foundation

enum American {
    /// British → American, matched at the start of a word (case kept: colour → color, Colour → Color,
    /// COLOUR → COLOR), and including the endings that follow (colours, coloured, normalised, …).
    private static let stems: [(String, String)] = [
        ("colour", "color"), ("neighbour", "neighbor"), ("behaviour", "behavior"), ("favour", "favor"),
        ("honour", "honor"), ("labour", "labor"), ("flavour", "flavor"), ("humour", "humor"), ("vapour", "vapor"),
        ("armour", "armor"), ("harbour", "harbor"), ("rumour", "rumor"), ("odour", "odor"), ("endeavour", "endeavor"),
        ("grey", "gray"), ("centre", "center"), ("centred", "centered"), ("centring", "centering"),
        ("metre", "meter"), ("millimetre", "millimeter"), ("centimetre", "centimeter"), ("kilometre", "kilometer"),
        ("litre", "liter"), ("fibre", "fiber"), ("calibre", "caliber"), ("sombre", "somber"), ("spectre", "specter"),
        ("analyse", "analyze"), ("analysed", "analyzed"), ("analysing", "analyzing"), ("analyser", "analyzer"),
        ("paralyse", "paralyze"),
        ("recognis", "recogniz"), ("normalis", "normaliz"), ("optimis", "optimiz"), ("organis", "organiz"),
        ("minimis", "minimiz"), ("maximis", "maximiz"), ("emphasise", "emphasize"), ("emphasised", "emphasized"),
        ("emphasising", "emphasizing"), ("visualis", "visualiz"), ("synchronis", "synchroniz"), ("initialis", "initializ"),
        ("prioritis", "prioritiz"), ("customis", "customiz"), ("finalis", "finaliz"), ("realis", "realiz"),
        ("stabilis", "stabiliz"), ("standardis", "standardiz"), ("summaris", "summariz"), ("utilis", "utiliz"),
        ("characteris", "characteriz"), ("categoris", "categoriz"), ("apologis", "apologiz"), ("equalis", "equaliz"),
        ("neutralis", "neutraliz"), ("localis", "localiz"), ("authoris", "authoriz"), ("rasteris", "rasteriz"),
        ("binaris", "binariz"), ("linearis", "lineariz"), ("generalis", "generaliz"), ("memoris", "memoriz"),
        ("personalis", "personaliz"), ("randomis", "randomiz"), ("serialis", "serializ"), ("symbolis", "symboliz"),
        ("criticis", "criticiz"), ("harmonis", "harmoniz"), ("modernis", "moderniz"), ("sanitis", "sanitiz"),
        ("vectoris", "vectoriz"), ("parametris", "parametriz"), ("regularis", "regulariz"), ("polaris", "polariz"),
        ("specialis", "specializ"), ("tokenis", "tokeniz"), ("quantis", "quantiz"), ("discretis", "discretiz"),
        ("licence", "license"), ("catalogue", "catalog"), ("dialogue", "dialog"), ("analogue", "analog"),
        ("cancelled", "canceled"), ("cancelling", "canceling"), ("modelled", "modeled"), ("modelling", "modeling"),
        ("labelled", "labeled"), ("labelling", "labeling"), ("levelled", "leveled"), ("levelling", "leveling"),
        ("signalled", "signaled"), ("signalling", "signaling"), ("travelled", "traveled"), ("travelling", "traveling"),
        ("channelled", "channeled"), ("totalled", "totaled"), ("fuelled", "fueled"), ("tunnelled", "tunneled"),
        ("artefact", "artifact"), ("programme", "program"), ("aluminium", "aluminum"), ("judgement", "judgment"),
        ("ageing", "aging"), ("defence", "defense"), ("offence", "offense"), ("practise", "practice"),
        ("sceptic", "skeptic"), ("manoeuvre", "maneuver"), ("whilst", "while"), ("amongst", "among"),
        ("learnt", "learned"), ("spelt", "spelled"), ("cheque", "check"),
        ("tyre", "tire"), ("plough", "plow"), ("draught", "draft"), ("mould", "mold"), ("smoulder", "smolder"),
    ]

    /// Words that start like a stem but are spelled the same in American English.
    private static let keep: Set<String> = ["realism", "realist", "realistic", "realistically", "organism", "organisms",
                                            "emphasis", "analyses", "greyhound", "polaris"]

    private static let lock = NSLock()
    private static var cache: [String: String] = [:]

    static func spelling(_ text: String) -> String {
        lock.lock()
        if let c = cache[text] { lock.unlock(); return c }
        lock.unlock()
        let out = convert(text)
        lock.lock()
        if cache.count > 20000 { cache.removeAll() }
        cache[text] = out
        lock.unlock()
        return out
    }

    private static func convert(_ text: String) -> String {
        let lower = text.lowercased()
        // quick test: nothing to change
        guard stems.contains(where: { lower.contains($0.0) }) else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var word = ""
        func flush() {
            if !word.isEmpty { out += americanWord(word); word = "" }
        }
        for ch in text {
            if ch.isLetter { word.append(ch) } else { flush(); out.append(ch) }
        }
        flush()
        return out
    }

    /// Parts that change wherever they are in a word (multicolour, bicoloured, …).
    private static let inner: [(String, String)] = [("colour", "color"), ("neighbour", "neighbor"), ("behaviour", "behavior")]

    private static func americanWord(_ w: String) -> String {
        var w = w
        var l = w.lowercased()
        if keep.contains(l) { return w }
        for (from, to) in inner where l.contains(from) && !l.hasPrefix(from) {
            w = w.replacingOccurrences(of: from, with: to)
                 .replacingOccurrences(of: from.prefix(1).uppercased() + from.dropFirst(), with: to.prefix(1).uppercased() + to.dropFirst())
                 .replacingOccurrences(of: from.uppercased(), with: to.uppercased())
            l = w.lowercased()
        }
        // the longest stem that starts the word
        var best: (String, String)?
        for s in stems where l.hasPrefix(s.0) {
            if best == nil || s.0.count > best!.0.count { best = s }
        }
        guard let (from, to) = best else { return w }
        let rest = String(w.dropFirst(from.count))
        let head = String(w.prefix(from.count))
        // keep the case: COLOUR → COLOR, Colour → Color, colour → color
        let replaced: String
        if head == head.uppercased() && head != head.lowercased() { replaced = to.uppercased() }
        else if head.first?.isUppercase == true { replaced = to.prefix(1).uppercased() + to.dropFirst() }
        else { replaced = to }
        // endings follow the new stem: "practise" → "practice" also as practised → practiced
        return replaced + rest
    }
}
