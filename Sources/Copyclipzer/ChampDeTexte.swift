import ApplicationServices
import Foundation

/// L'état du champ focalisé : son rôle AX et le mot qui précède le curseur. Les deux
/// se lisent sur le MÊME élément, pour ne pas payer deux recherches de focus.
struct EtatDuChamp {
    let role: String?
    let fragment: String?
}

/// Lecture, par l'API d'accessibilité, du champ qui a le focus.
///
/// La barre de frappe s'en sert pour trois choses, et jamais pour lire au-delà du
/// strict nécessaire :
///
/// 1. refuser les champs qui ne sont pas du texte (bouton, liste, mot de passe) ;
/// 2. connaître le mot réel qui précède le curseur, pour que les lettres déjà
///    présentes dans le champ comptent autant que celles qu'on vient de taper ;
/// 3. vérifier ce même mot au moment d'insérer.
///
/// Les appels peuvent coûter des dizaines de millisecondes dans un navigateur : ils
/// partent donc d'une file de fond, avec un délai de garde, et jamais du callback du
/// tap clavier. Un `nil` n'est pas une erreur : beaucoup d'applications n'exposent
/// pas leur champ, et l'assemblage retombe alors sur le tampon de frappe.
enum ChampDeTexte {
    /// Le rôle AX et le fragment avant le curseur, en une seule lecture.
    static func etatDuChampFocalise() -> EtatDuChamp {
        guard let element = elementFocalise() else {
            return EtatDuChamp(role: nil, fragment: nil)
        }
        AXUIElementSetMessagingTimeout(element, 0.25)
        let role = valeurDeLElement(element, kAXRoleAttribute) as? String
        return EtatDuChamp(role: role, fragment: dernierFragmentDeLElement(element))
    }

    /// Le rôle AX du champ focalisé, ou `nil` quand l'application ne le publie pas.
    static func roleDuChampFocalise() -> String? {
        guard let element = elementFocalise() else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.25)
        guard let valeur = valeurDeLElement(element, kAXRoleAttribute) else { return nil }
        return valeur as? String
    }

    /// Le mot qui précède le curseur, lu sur les 80 dernières unités environ. Rend la
    /// chaîne vide quand le curseur suit un blanc, et `nil` quand le champ n'expose ni
    /// la sélection ni sa valeur.
    static func dernierFragmentAvantLeCurseur(longueurMax: Int = 80) -> String? {
        guard let element = elementFocalise() else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.25)
        return dernierFragmentDeLElement(element, longueurMax: longueurMax)
    }

    private static func dernierFragmentDeLElement(_ element: AXUIElement,
                                                  longueurMax: Int = 80) -> String?
    {
        guard let plage = plageDeSelection(element) else { return nil }
        let fin = plage.location
        guard fin > 0 else { return "" }
        let debut = max(0, fin - longueurMax)
        if let texte = textePourPlage(element, CFRange(location: debut, length: fin - debut)) {
            return dernierFragmentSansBlanc(texte)
        }
        // Tous les champs ne savent pas rendre une plage, mais beaucoup publient leur
        // valeur entière. On ne la lit qu'en repli, et seulement sur les derniers
        // caractères utiles.
        guard let valeur = valeurDeLElement(element, kAXValueAttribute) as? String else {
            return nil
        }
        let unites = Array(valeur.utf16)
        guard fin <= unites.count else { return nil }
        let sousChaine = String(decoding: unites[max(0, fin - longueurMax)..<fin], as: UTF16.self)
        return dernierFragmentSansBlanc(sousChaine)
    }

    private static func elementFocalise() -> AXUIElement? {
        let systeme = AXUIElementCreateSystemWide()
        guard let brut = valeurDeLElement(systeme, kAXFocusedUIElementAttribute),
              CFGetTypeID(brut) == AXUIElementGetTypeID() else { return nil }
        return (brut as! AXUIElement)
    }

    private static func valeurDeLElement(_ element: AXUIElement, _ attribut: String) -> CFTypeRef? {
        var brut: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribut as CFString, &brut) == .success
        else { return nil }
        return brut
    }

    private static func plageDeSelection(_ element: AXUIElement) -> CFRange? {
        guard let brut = valeurDeLElement(element, kAXSelectedTextRangeAttribute),
              CFGetTypeID(brut) == AXValueGetTypeID() else { return nil }
        var plage = CFRange()
        guard AXValueGetValue(brut as! AXValue, .cfRange, &plage) else { return nil }
        return plage
    }

    private static func textePourPlage(_ element: AXUIElement, _ plage: CFRange) -> String? {
        var demande = plage
        guard let valeur = AXValueCreate(.cfRange, &demande) else { return nil }
        var brut: CFTypeRef?
        let erreur = AXUIElementCopyParameterizedAttributeValue(
            element, kAXStringForRangeParameterizedAttribute as CFString, valeur, &brut)
        guard erreur == .success, let brut else { return nil }
        return brut as? String
    }
}
