// Nebulist — narrowband astrophotography processing for macOS
// Copyright (C) 2026 Bernd Zweverink
// SPDX-License-Identifier: GPL-3.0-or-later

import SwiftUI

struct FTPFolderPreview: View {
    let target: SkyCatalog.Object
    @StateObject private var field = FieldImageLoader()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(SkyCatalog.title(target))
                .font(.headline).lineLimit(2)
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(.black)
                if let image = field.image {
                    Image(nsImage: image).resizable().scaledToFit()
                } else if field.failed {
                    Text(LS("Sky survey image unavailable"))
                        .font(.caption).foregroundStyle(.white.opacity(0.75))
                }
            }
            .frame(maxHeight: .infinity)
            .processingOverlay(field.image == nil && !field.failed)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            Text("DSS2 · CDS")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.12))
        }
        .task {
            await field.load(ra: target.ra, dec: target.dec, fovW: min(12, max(0.35, target.radius * 3)))
        }
    }

    static func target(named folder: String) -> SkyCatalog.Object? {
        let name = normalized(folder)
        let ids = name.split(separator: " ").compactMap { catalogIDs[String($0)] }
        if !ids.isEmpty {
            let first = ids[0]
            return ids.allSatisfy { $0.name == first.name } ? first : nil
        }
        let padded = " " + name + " "
        let matches = commonNames.filter { padded.contains($0.phrase) }
        guard let best = matches.first else { return nil }
        return matches.dropFirst().contains {
            $0.phrase.count == best.phrase.count && $0.object.name != best.object.name
        } ? nil : best.object
    }

    private static let catalogIDs: [String: SkyCatalog.Object] = {
        var entries: [String: SkyCatalog.Object] = [:]
        for object in SkyCatalog.objects {
            for alias in object.name.components(separatedBy: " · ") {
                let key = normalized(alias)
                if key.range(of: #"^[a-z]+[0-9]+[a-z]?$"#, options: .regularExpression) != nil {
                    entries[key] = object
                }
            }
        }
        return entries
    }()

    private static let commonNames: [(phrase: String, object: SkyCatalog.Object)] = SkyCatalog.objects.compactMap { object in
        let title = SkyCatalog.title(object)
        guard title != object.name, let common = title.components(separatedBy: " · ").last else { return nil }
        let name = normalized(common)
        return name.count >= 4 ? (" " + name + " ", object) : nil
    }.sorted { $0.phrase.count > $1.phrase.count }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\b(ngc|ic|m|b|ldn|lbn|sh2)\s+0*(?=[0-9])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\b(ngc|ic|m|b|ldn|lbn|sh2)0+(?=[0-9])"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}
