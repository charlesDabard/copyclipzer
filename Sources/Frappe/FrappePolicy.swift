import Foundation

// Les décisions PURES de la barre de frappe : ce qu'une touche signifie pour le mot
// en cours, quand le mot est abandonné, et quel fragment précède le curseur dans le
// texte lu par l'accessibilité.
//
// Ce fichier est symlinké dans la cible de test : il n'importe ni AppKit, ni
// CoreGraphics. Le tap traduit un `CGEvent` en `ToucheFrappee` avec
// `classerFrappe`, et tout ce qui décide ensuite est ici.

/// Une touche telle que la barre de frappe la comprend. Le caractère est celui que
/// la disposition active produit, modificateurs ignorés : c'est le texte qui part
/// réellement dans le champ, pas la touche physique.
enum ToucheFrappee: Equatable {
    case caractere(String)
    case espace
    case retour
    case tabulation
    case effacement
    case effacementAvant
    case echappement
    case deplacement
    case autre
}

/// Traduit un code de touche et le caractère produit en intention de frappe.
///
/// Les codes sont ceux de `CGEvent.keyboardEventKeycode`, stables sur macOS. Les
/// touches de déplacement sont regroupées : elles changent toutes le curseur, donc
/// le mot en cours ne vaut plus rien, sans qu'il faille les distinguer ensuite.
func classerFrappe(code: Int64, caractere: String?) -> ToucheFrappee {
    switch code {
    case 36, 76: return .retour
    case 48: return .tabulation
    case 51: return .effacement
    case 117: return .effacementAvant
    case 53: return .echappement
    case 123, 124, 125, 126, 115, 119, 116, 121: return .deplacement
    default: break
    }
    guard let caractere, let premier = caractere.first else { return .autre }
    if caractere == " " || premier.isWhitespace { return .espace }
    if let scalaire = premier.unicodeScalars.first, scalaire.value < 0x20 { return .autre }
    return .caractere(caractere)
}

/// Le mot en cours de frappe, tenu entre deux blancs. Le tampon ne décide QUE du
/// texte tapé : il ne connaît ni le champ visé, ni l'application, ni la base.
///
/// Il s'abandonne après `delaiDAbandon` sans frappe. C'est un filet contre les
/// changements de contexte qu'aucun événement ne signale (un curseur déplacé par un
/// script, une dictée), et la raison pour laquelle l'insertion vérifie ensuite, par
/// l'accessibilité, que le mot est bien encore là avant d'effacer quoi que ce soit.
struct TamponDeFrappe {
    /// Le mot courant, vide quand aucun mot n'est en cours.
    private(set) var mot: String = ""
    /// L'instant de la dernière touche, en secondes monotones.
    private(set) var derniereFrappe: Double = -.infinity

    /// Au-delà, le mot est considéré abandonné. Cinq secondes couvrent une hésitation
    /// au milieu d'un mot sans coller deux fragments séparés par une relecture.
    static let delaiDAbandon: Double = 5

    /// Consomme une touche et dit si un mot non vide est en cours APRÈS elle.
    /// `true` demande donc à l'assemblage de montrer ou rafraîchir la barre.
    mutating func recevoir(_ touche: ToucheFrappee, a instant: Double) -> Bool {
        if instant - derniereFrappe > Self.delaiDAbandon {
            mot = ""
        }
        derniereFrappe = instant
        switch touche {
        case let .caractere(texte):
            mot.append(contentsOf: texte)
            return true
        case .effacement:
            if !mot.isEmpty { mot.removeLast() }
            return !mot.isEmpty
        case .espace, .retour, .tabulation, .effacementAvant, .echappement, .deplacement:
            mot = ""
            return false
        case .autre:
            // Une touche de fonction, un média, une touche morte non résolue : elle
            // ne change ni le mot ni le curseur. On laisse la barre telle quelle.
            return !mot.isEmpty
        }
    }

    mutating func reinitialiser() {
        mot = ""
        derniereFrappe = -.infinity
    }
}

/// Le fragment qui suit le dernier blanc d'un texte, blanc final compris. Sert à
/// comparer le mot du tampon au mot réellement présent avant le curseur.
func dernierFragmentSansBlanc(_ texte: String) -> String {
    var fragment = ""
    for caractere in texte.reversed() {
        if caractere.isWhitespace { break }
        fragment.insert(caractere, at: fragment.startIndex)
    }
    return fragment
}

/// La forme de comparaison d'un mot : casse et accents ignorés. « École », « ecole »
/// et « ÉCOLE » se rencontrent ici, et c'est cette même forme qui sert au filtrage
/// des suggestions comme à la vérification avant insertion.
func cleDeFrappe(_ texte: String) -> String {
    texte.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
}

/// La clé de recherche d'un titre ou d'un texte : blocs de tête et de queue retirés
/// avant le repli. Un texte copié qui commence par une espace reste ainsi trouvable
/// par son premier mot, et c'est exactement ce que la barre promet.
func cleDeRecherche(_ texte: String) -> String {
    cleDeFrappe(texte.trimmingCharacters(in: .whitespacesAndNewlines))
}

/// La forme repliée d'une entrée, pour la recherche de préfixe de la barre : titre et
/// texte complets, mis bout à bout, sans espace de tête quand le titre est vide.
///
/// L'espace compte : une image OCRisée a un titre vide et tout son texte dans
/// `searchText`. Coller « titre + espace + texte » sans filtrer le titre vide donnait
/// une forme qui commençait par une espace, et le préfixe tapé ne la rencontrait
/// jamais. Mesuré sur la base réelle le 2026-12-13 : 103 entrées dans ce cas.
func texteNormalise(titre: String, texte: String) -> String {
    cleDeFrappe(([titre, texte].filter { !$0.isEmpty }.joined(separator: " "))
        .trimmingCharacters(in: .whitespacesAndNewlines))
}
