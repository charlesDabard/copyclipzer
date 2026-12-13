import AppKit
import Carbon.HIToolbox

/// L'assemblage de la barre de frappe : reçoit les touches du tap, tient le mot en
/// cours, interroge la base, et n'affiche que ce que les règles pures autorisent.
///
/// Glu AppKit non testée, comme le reste de l'assemblage : les décisions (tampon,
/// suggestions, autorisations, Tab) vivent dans `Sources/Frappe/` et sont symlinkées
/// dans la cible de test. Ici, on ne fait que les brancher.
final class BarreDeFrappeControleur {
    private let store: Store
    private let reglages: Reglages
    private let paster: Paster
    private let panneau = BarreDeFrappePanel()

    private var tampon = TamponDeFrappe()
    private var autorisee = false
    private var roleDuChamp: String?
    private var suggestions: [SuggestionFrappe] = []

    /// Un compteur par mot : une vérification d'accessibilité ou une insertion
    /// commencée sur un mot est abandonnée si le mot a changé entre-temps.
    private var generationDuMot = 0
    private var travailEnAttente: DispatchWorkItem?
    private var masquage: Timer?

    private var moniteurClic: Any?
    private var observateurActivation: NSObjectProtocol?

    init(store: Store, reglages: Reglages, paster: Paster) {
        self.store = store
        self.reglages = reglages
        self.paster = paster

        panneau.onChoisir = { [weak self] suggestion in
            self?.accepter(suggestion)
        }

        // Un clic ailleurs = un curseur déplacé. Le moniteur ne voit pas les clics
        // dans nos propres fenêtres, donc un clic sur une suggestion ne passe pas ici.
        moniteurClic = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown,
                                                                    .rightMouseDown])
        { [weak self] _ in
            self?.oublierLeMotSiNecessaire()
        }

        // Changer d'application change le champ sous le curseur, et un Cmd-Tab ne
        // produit aucun clic. On repart de zéro à chaque activation, la nôtre comprise.
        observateurActivation = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main)
        { [weak self] _ in
            self?.oublierLeMotSiNecessaire()
        }
    }

    deinit {
        if let moniteurClic { NSEvent.removeMonitor(moniteurClic) }
        if let observateurActivation {
            NSWorkspace.shared.notificationCenter.removeObserver(observateurActivation)
        }
    }

    /// Le point d'entrée du tap, appelé sur le fil principal pour CHAQUE frappe
    /// ordinaire. Il doit rendre la main vite : il ne fait que tenir le tampon et
    /// programmer le travail lourd. Rend `true` seulement quand la barre avale Tab.
    func touche(_ touche: ToucheFrappee, evenement: CGEvent) -> Bool {
        let drapeaux = evenement.flags
        let commande = drapeaux.contains(.maskCommand)
        let controle = drapeaux.contains(.maskControl)
        let option = drapeaux.contains(.maskAlternate)
        let majuscule = drapeaux.contains(.maskShift)

        if touche == .tabulation {
            if doitAccepterTab(touche, commande: commande, controle: controle,
                               option: option, majuscule: majuscule,
                               barreVisible: panneau.estVisible,
                               aDesSuggestions: autorisee && !suggestions.isEmpty)
            {
                accepter(suggestions[0])
                return true
            }
            oublierLeMotSiNecessaire()
            return false
        }

        if commande || controle {
            // Un raccourci ne construit pas un mot. Ceux qui changent le texte ou le
            // curseur rendent le tampon faux ; les autres (Cmd-S, Cmd-C) le laissent
            // vivre, pour qu'enregistrer au milieu d'un mot ne le perde pas.
            let code = evenement.getIntegerValueField(.keyboardEventKeycode)
            if [0, 6, 7, 9, 123, 124, 125, 126, 115, 119].contains(code) {
                oublierLeMotSiNecessaire()
            }
            return false
        }

        guard applicationAutoriseeMaintenant() else {
            oublierLeMotSiNecessaire()
            return false
        }

        let motAvant = tampon.mot
        let motEnCours = tampon.recevoir(touche, a: ProcessInfo.processInfo.systemUptime)

        guard motEnCours else {
            oublierLeMotSiNecessaire()
            return false
        }

        if touche == .effacement || touche == .autre {
            rafraichirBientot()
            return false
        }

        if motAvant.isEmpty {
            verifierLeChamp()
        } else {
            rafraichirBientot()
        }
        return false
    }

    /// Coupe la barre et oublie le mot. Appelé quand un réglage la rend muette.
    func masquer() {
        oublierLeMot()
    }

    // MARK: - Autorisations

    /// Le contrôle qui ne demande pas l'accessibilité : réglages, application de
    /// devant, saisie sécurisée. Le rôle du champ, lui, se lit à part et une fois par
    /// mot (voir `verifierLeChamp`).
    private func applicationAutoriseeMaintenant() -> Bool {
        let app = NSWorkspace.shared.frontmostApplication
        return barreDeFrappeAutorisee(
            modeActif: reglages.barreDeFrappeActive,
            modePartage: reglages.modePartageEcran,
            estNotreApp: app?.bundleIdentifier == Bundle.main.bundleIdentifier,
            identifiantApp: app?.bundleIdentifier,
            appsExclues: Set(reglages.appsExclues),
            saisieSecurisee: IsSecureEventInputEnabled(),
            roleDuChamp: nil)
    }

    /// Au premier caractère d'un mot, on demande à l'accessibilité si le champ est
    /// bien un champ de texte. Une fois par mot et non par frappe : les appels AX
    /// peuvent coûter cher dans un navigateur, et le champ ne change pas au milieu
    /// d'un mot sans un clic ou une activation, tous deux déjà surveillés.
    private func verifierLeChamp() {
        generationDuMot += 1
        let jeton = generationDuMot
        let app = NSWorkspace.shared.frontmostApplication
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let role = ChampDeTexte.roleDuChampFocalise()
            DispatchQueue.main.async {
                guard let self, self.generationDuMot == jeton else { return }
                self.roleDuChamp = role
                let autorisee = barreDeFrappeAutorisee(
                    modeActif: self.reglages.barreDeFrappeActive,
                    modePartage: self.reglages.modePartageEcran,
                    estNotreApp: app?.bundleIdentifier == Bundle.main.bundleIdentifier,
                    identifiantApp: app?.bundleIdentifier,
                    appsExclues: Set(self.reglages.appsExclues),
                    saisieSecurisee: IsSecureEventInputEnabled(),
                    roleDuChamp: role)
                self.autorisee = autorisee
                if autorisee, !self.tampon.mot.isEmpty {
                    self.rafraichir()
                } else {
                    self.panneau.masquer()
                }
            }
        }
    }

    // MARK: - Suggestions

    private func rafraichirBientot(delai: Double = 0.05) {
        // Un rafraîchissement déjà programmé suffit : on ne le remplace pas, sinon
        // une frappe continue (plus rapide que le délai) repousserait sans fin le
        // premier affichage. Le travail relit le mot au moment où il s'exécute, donc
        // il ne peut pas poser une suggestion périmée.
        guard travailEnAttente == nil else { return }
        let travail = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.travailEnAttente = nil
            self.rafraichir()
        }
        travailEnAttente = travail
        DispatchQueue.main.asyncAfter(deadline: .now() + delai, execute: travail)
    }

    private func rafraichir() {
        guard autorisee,
              reglages.barreDeFrappeActive,
              !reglages.modePartageEcran,
              reglages.suggestionsDictionnaire || reglages.suggestionsHistorique,
              !tampon.mot.isEmpty else {
            panneau.masquer()
            return
        }
        let mot = tampon.mot
        let dictionnaire = journal.essayer("barre", "lecture du dictionnaire") {
            try store.dictionnaireTout()
        } ?? []
        let candidats = journal.essayer("barre", "candidats de l'historique") {
            try store.candidatsDeFrappe(pour: mot, limit: 40)
        } ?? []
        let trouvees = suggestionsDeFrappe(
            mot: mot,
            dictionnaire: dictionnaire,
            historique: candidats,
            proposerDictionnaire: reglages.suggestionsDictionnaire,
            proposerHistorique: reglages.suggestionsHistorique)
        // Une frappe a pu tomber pendant la lecture : la requête ne doit pas reposer
        // une barre sur un mot périmé.
        guard mot == tampon.mot else { return }
        suggestions = trouvees
        panneau.afficher(mot: mot, suggestions: trouvees)
        programmerLeMasquage()
    }

    private func programmerLeMasquage() {
        masquage?.invalidate()
        masquage = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            self?.oublierLeMot()
        }
    }

    // MARK: - Insertion

    private func accepter(_ suggestion: SuggestionFrappe) {
        let mot = tampon.mot
        guard !mot.isEmpty else { return }
        let jeton = generationDuMot
        panneau.masquer()

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let reel = ChampDeTexte.dernierFragmentAvantLeCurseur()
            DispatchQueue.main.async {
                guard let self, self.generationDuMot == jeton else { return }
                let longueur: Int
                if let reel {
                    // Le champ répond : le mot réel doit correspondre à celui du
                    // tampon. L'égalité stricte refusait aussi les cas où le champ
                    // contient un peu plus de texte avant le mot suivi (un caractère
                    // arrivé avant le tap, une composition) : on accepte alors le
                    // SUFFIXE, et on n'efface que la partie réellement suivie. Un mot
                    // qui ne finit pas par celui du tampon reste un refus : il veut
                    // dire que le curseur a bougé sans qu'on le voie.
                    guard !reel.isEmpty else {
                        journal.alerte("barre", "champ vide devant le curseur, insertion annulée")
                        return
                    }
                    let cleDuChamp = cleDeRecherche(reel)
                    let cleDuMot = cleDeRecherche(mot)
                    if cleDuChamp == cleDuMot {
                        longueur = reel.count
                    } else if cleDuChamp.hasSuffix(cleDuMot) {
                        longueur = mot.count
                    } else {
                        journal.alerte("barre", "mot du champ différent du tampon dans "
                            + "\(Paster.appDeDevant()) (champ \(reel.count) caractères, "
                            + "tampon \(mot.count)), insertion annulée")
                        return
                    }
                } else {
                    // Pas d'accessibilité : le tampon est la seule mesure, et il vient
                    // d'être tenu par les frappes de l'utilisateur.
                    longueur = mot.count
                }
                guard longueur > 0 else { return }
                self.tampon.reinitialiser()
                self.generationDuMot += 1
                self.suggestions = []
                self.travailEnAttente?.cancel()
                self.masquage?.invalidate()
                self.masquage = nil
                self.paster.remplacer(par: suggestion.texte, effacer: longueur)
            }
        }
    }

    // MARK: - Sortie

    private func oublierLeMotSiNecessaire() {
        if !tampon.mot.isEmpty || panneau.estVisible {
            oublierLeMot()
        }
    }

    private func oublierLeMot() {
        generationDuMot += 1
        tampon.reinitialiser()
        travailEnAttente?.cancel()
        travailEnAttente = nil
        suggestions = []
        autorisee = false
        roleDuChamp = nil
        masquage?.invalidate()
        masquage = nil
        panneau.masquer()
    }
}
