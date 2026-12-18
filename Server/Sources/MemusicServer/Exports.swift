// The source protocol and the plugin protocol live in MemusicPluginKit, which plugins build against without the
// server. Re-exported, so the server's own code and its command line see them as before.
@_exported import MemusicPluginKit
import Foundation

/// Lowercase letters and digits only: for matching names written differently across sources.
func comparable(_ s: String) -> String {
    s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).filter { $0.isLetter || $0.isNumber }
}
