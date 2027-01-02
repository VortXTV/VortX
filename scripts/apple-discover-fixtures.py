"""Shared model projections for the two Discover picker test executables."""
import sys
from pathlib import Path
def decl(source, name, indent=""):
    start = source.index(name)
    return source[start:source.index("\n"+indent+"}",start)+len(indent)+2]
core = Path("app/SourcesShared/CoreModels.swift").read_text()
prefs = Path("app/SourcesShared/CatalogPreferences.swift").read_text()
types = ["struct CoreDiscover:", "struct CoreDiscoverSelectable:", "struct CoreSelectablePage:",
         "struct CoreSelectableType:", "struct CoreSelectableCatalog:", "struct CoreSelectableExtra:",
         "struct CoreSelectableExtraOption:", "struct CoreCatalogPage:", "struct CoreResourceRequest:",
         "struct CoreResourcePath:", "enum CoreLoadable<", "struct CoreRequest:", "struct CoreRequestPath:",
         "enum LiveTypes {", "struct CoreMeta:", "struct CoreLink:"]
parts = ["import Foundation"] + [decl(core, name) for name in types]
parts.append("enum CoreMetaItem { " + decl(core, "struct Credit: Equatable, Sendable {", "    ") + " }")
parts += [decl(prefs, name) for name in ["struct DiscoverFilters:", "extension CoreMeta {", "extension DiscoverFilters {"]]
shared = Path("app/SourcesShared")
parts.append((shared / "FilmWatchOrders.swift").read_text())
source = (shared / "PortableWatchHistory.swift").read_text()
parts.append("enum PortableWatchHistory { " + source[source.index("private static let reservedIDs"):source.index("private static func decimal")] + " }")
projection = (shared / "HomeProjection.swift").read_text()
parts.append("enum HomeProjection { " + decl(projection, "static func identity(type:", "    ") + " }")
Path(sys.argv[1]).write_text("\n".join(parts) + "\n")
