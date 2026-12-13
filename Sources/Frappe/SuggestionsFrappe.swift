import Foundation

// Les décisions PURES de ce que la barre propose : quelles entrées correspondent au
// mot en cours, dans quel ordre, et ce que chaque ligne montre. Le dictionnaire
// personnel passe devant, l'historique complète ensuite.
//
// Fichier symlinké dans la cible de test : ni AppKit ni CoreGraphics ici. Les
// candidats de l'historique sont déjà lus en base, cette fonction ne fait que les
// filtrer et les classer.

enum SourceSuggestion: Equatable {
    case dictionnaire
    case historique
}

/// Une suggestion prête à dessiner et à insérer. `texte` est la charge utile
/// complète : c'est elle qui remplace le mot tapé, jamais l'aperçu tronqué.
struct SuggestionFrappe: Identifiable, Equatable {
    let id: String
    let source: SourceSuggestion
    let titre: String
    let apercu: String
    let texte: String
}

/// Ramène un texte sur une ligne, espaces compactés, et le coupe au plafond demandé.
/// Sans cette coupe, une entrée de 50 000 caractères ferait une barre large comme
/// trois écrans, et le tri par pertinence ne changerait plus rien à l'écran.
func extraitSurUneLigne(_ texte: String, plafond: Int = 80) -> String {
    let ligne = texte.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    let compact = ligne.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    return compact.count <= plafond ? compact : String(compact.prefix(plafond)) + "…"
}

/// Les suggestions du mot en cours, dictionnaire d'abord, historique ensuite.
///
/// La correspondance est un PRÉFIXE, comparé casse et accents ignorés : taper
/// « adr » propose « adresse », pas une entrée qui contient « adr » au milieu. Une
/// suggestion du dictionnaire passe avant l'historique même quand elle est moins
/// récente : c'est un choix explicite de Charles, le dictionnaire est la source
/// volontaire.
func suggestionsDeFrappe(mot: String,
                         dictionnaire: [DictionnaireEntree],
                         historique: [ClipItem],
                         proposerDictionnaire: Bool,
                         proposerHistorique: Bool,
                         plafond: Int = 5) -> [SuggestionFrappe]
{
    let cle = cleDeRecherche(mot)
    guard !cle.isEmpty, plafond > 0 else { return [] }

    var sorties: [SuggestionFrappe] = []

    if proposerDictionnaire {
        // Rang 0 : le raccourci commence par le mot. Rang 1 : le texte lui-même
        // commence par le mot, pour retrouver un extrait dont on connaît le début
        // sans se souvenir du raccourci. À rang égal, le raccourci le plus court
        // d'abord, puis le plus récemment modifié.
        let classees = dictionnaire.compactMap { entree -> (Int, DictionnaireEntree)? in
            if cleDeRecherche(entree.motCle).hasPrefix(cle) { return (0, entree) }
            if cleDeRecherche(entree.texte).hasPrefix(cle) { return (1, entree) }
            return nil
        }.sorted { gauche, droite in
            if gauche.0 != droite.0 { return gauche.0 < droite.0 }
            if gauche.1.motCle.count != droite.1.motCle.count {
                return gauche.1.motCle.count < droite.1.motCle.count
            }
            return gauche.1.modifiedAt > droite.1.modifiedAt
        }
        for (_, entree) in classees {
            sorties.append(SuggestionFrappe(id: "dictionnaire:" + entree.id,
                                            source: .dictionnaire,
                                            titre: entree.motCle,
                                            apercu: extraitSurUneLigne(entree.texte),
                                            texte: entree.texte))
            if sorties.count >= plafond { return sorties }
        }
    }

    if proposerHistorique {
        let textesDuDictionnaire = Set(dictionnaire.map(\.texte))
        let classees = historique.compactMap { entree -> (Int, ClipItem)? in
            // Une image n'a pas de texte à insérer, et une entrée dont la charge
            // utile est déjà dans le dictionnaire n'a rien à ajouter.
            guard !entree.searchText.isEmpty,
                  !textesDuDictionnaire.contains(entree.searchText) else { return nil }
            if cleDeRecherche(entree.title).hasPrefix(cle) { return (0, entree) }
            if cleDeRecherche(entree.searchText).hasPrefix(cle) { return (1, entree) }
            return nil
        }.sorted { gauche, droite in
            if gauche.0 != droite.0 { return gauche.0 < droite.0 }
            return gauche.1.createdAt > droite.1.createdAt
        }
        for (_, entree) in classees {
            let texte = entree.title.isEmpty ? entree.searchText : entree.title
            sorties.append(SuggestionFrappe(id: "historique:" + entree.id,
                                            source: .historique,
                                            titre: extraitSurUneLigne(texte, plafond: 70),
                                            apercu: "",
                                            texte: entree.searchText))
            if sorties.count >= plafond { break }
        }
    }

    return sorties
}
