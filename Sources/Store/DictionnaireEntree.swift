import Foundation

/// Une entrée du dictionnaire personnel : un raccourci et le texte qu'il insère.
/// Le raccourci est comparé en préfixe, casse et accents ignorés, pendant la frappe.
struct DictionnaireEntree: Equatable, Identifiable {
    let id: String
    var motCle: String
    var texte: String
    let createdAt: Double
    var modifiedAt: Double
}

/// Le raccourci proposé pour un texte déjà copié : son premier mot, en minuscules,
/// borné à 24 caractères. Sert au bouton livre du panneau, qui ouvre le dictionnaire
/// avec le texte prérempli et le curseur dans le champ du raccourci.
func motClePropose(pour texte: String) -> String {
    let premier = texte.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
    return String(premier.prefix(24)).lowercased()
}
