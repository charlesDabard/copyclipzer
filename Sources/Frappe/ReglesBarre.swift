import Foundation

// Les décisions PURES de sûreté de la barre de frappe : dans quelle application
// elle a le droit de paraître, dans quel champ, et quand Tab lui appartient.
//
// Fichier symlinké dans la cible de test. Aucun rôle d'accessibilité n'est deviné
// ici : les chaînes sont celles d'AXUIElement, recopiées parce que ce fichier ne
// peut pas importer ApplicationServices sans alourdir le binaire de test.

/// Les rôles qui désignent un champ où l'on écrit. Un rôle inconnu (`nil`, lecture
/// refusée) est traité comme un champ : mieux vaut une barre de trop qu'une barre
/// absente dans une application qui n'expose rien, et la saisie sécurisée reste le
/// filet des champs de mot de passe.
func roleEstChampDeTexte(_ role: String?) -> Bool {
    guard let role else { return true }
    switch role {
    case "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField":
        return true
    default:
        return false
    }
}

/// Les applications où la barre ne paraît jamais, quels que soient les réglages.
///
/// Les terminaux classiques d'abord : Tab y fait la complétion du shell, et l'avaler
/// casserait un geste plus utile que la suggestion. cmux n'y est PAS : c'est
/// l'interface dans laquelle Charles écrit, et il y veut la barre. S'il préfère la
/// complétion du shell, le réglage « Applications exclues » la coupe pour cmux comme
/// pour le reste. Les gestionnaires de mots de passe ensuite, même si la saisie
/// sécurisée les couvre déjà : ce sont les applications où une suggestion d'historique
/// serait le plus grave.
let applicationsSansBarreDeFrappe: Set<String> = [
    "com.apple.Terminal",
    "com.googlecode.iterm2",
    "dev.warp.Warp-Stable",
    "com.mitchellh.ghostty",
    "net.kovidgoyal.kitty",
    "org.alacritty",
    "com.github.wez.wezterm",
    "co.zeit.hyper",
    "com.raphaelamorim.rio",
    "com.apple.SecurityAgent",
    "com.1password.1password",
    "com.1password.7",
    "com.bitwarden.desktop",
    "org.keepassxc.keepassxc",
]

/// La barre a-t-elle le droit de paraître maintenant ? Toutes les raisons de refus
/// sont ici, dans un ordre qui n'a pas d'importance : la première qui parle tranche.
func barreDeFrappeAutorisee(modeActif: Bool,
                            modePartage: Bool,
                            estNotreApp: Bool,
                            identifiantApp: String?,
                            appsExclues: Set<String>,
                            saisieSecurisee: Bool,
                            roleDuChamp: String?) -> Bool
{
    guard modeActif, !modePartage, !estNotreApp, !saisieSecurisee else { return false }
    if let identifiantApp {
        if appsExclues.contains(identifiantApp) { return false }
        if applicationsSansBarreDeFrappe.contains(identifiantApp) { return false }
    }
    return roleEstChampDeTexte(roleDuChamp)
}

/// Tab n'appartient à la barre que lorsque celle-ci est visible, qu'elle a quelque
/// chose à insérer, et qu'aucun modificateur ne l'accompagne. Maj+Tab, Cmd+Tab,
/// Ctrl+Tab et Option+Tab gardent donc leur sens partout, y compris quand la barre
/// est ouverte.
func doitAccepterTab(_ touche: ToucheFrappee,
                     commande: Bool,
                     controle: Bool,
                     option: Bool,
                     majuscule: Bool,
                     barreVisible: Bool,
                     aDesSuggestions: Bool) -> Bool
{
    guard touche == .tabulation else { return false }
    guard !commande, !controle, !option, !majuscule else { return false }
    return barreVisible && aDesSuggestions
}

/// Combien de caractères effacer avant d'insérer la suggestion, ou `nil` quand le
/// tampon est vide (il n'y a rien à remplacer).
///
/// `champ` est le fragment qui précède le curseur, lu par l'accessibilité. Il peut
/// être `nil` (l'application ne publie rien) ou ne pas correspondre au tampon : un
/// terminal expose tout son écran, et une plage AX peut être en retard. Le tampon
/// fait alors foi, parce que c'est lui qui a suivi les frappes et que tous les
/// changements de contexte connus (clic, flèche, changement d'application) le
/// réinitialisent. Quand le fragment correspond exactement, sa longueur est utilisée,
/// pour ne pas dépendre d'un comptage différent sur les caractères composés.
func longueurARemplacer(champ: String?, tampon: String) -> Int? {
    guard !tampon.isEmpty else { return nil }
    guard let champ, !champ.isEmpty else { return tampon.count }
    let cleDuChamp = cleDeRecherche(champ)
    let cleDuTampon = cleDeRecherche(tampon)
    if cleDuChamp == cleDuTampon { return champ.count }
    return tampon.count
}
