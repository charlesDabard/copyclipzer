import AppKit
import Carbon.HIToolbox

/// L'assemblage de la liste pendant la frappe : reçoit les touches du tap, tient le
/// mot en cours, lit le champ par l'accessibilité, puis confie à l'assemblage le soin
/// de remplir la même liste que le panneau fn+Maj. Le panneau de frappe ne prend
/// jamais le focus ; Tab insère la première ligne.
///
/// Glu AppKit non testée, comme le reste de l'assemblage : les décisions (tampon,
/// mot de travail, longueur à remplacer, autorisations, Tab) vivent dans
/// `Sources/Frappe/` et sont symlinkées dans la cible de test.
final class BarreDeFrappeControleur {
    private let reglages: Reglages
    private let paster: Paster
    /// La liste non activante. Elle a son propre modèle : celui du panneau fn+Maj
    /// garde son état de recherche focalisée.
    let panneau = PanneauListeDeFrappe()

    /// Remplit le modèle de la liste pour un mot. Posé par l'assemblage, qui possède
    /// la base, le dictionnaire et la même fonction de filtrage que le panneau fn+Maj.
    var filtrer: ((String) -> Void)?
    /// L'entrée à insérer pour l'identifiant d'une ligne de la liste.
    var entreeDeLaLigne: ((String) -> ClipItem?)?

    private var tampon = TamponDeFrappe()
    /// Le mot réellement proposé et remplacé : le mot du champ quand l'accessibilité
    /// le donne, le tampon sinon. Voir `motDeTravail`.
    private var motAffiche = ""
    private var autorisee = false

    /// Un compteur par mot : une vérification d'accessibilité ou une insertion
    /// commencée sur un mot est abandonnée si le mot a changé entre-temps.
    private var generationDuMot = 0
    private var travailEnAttente: DispatchWorkItem?
    private var masquage: Timer?

    private var moniteurClic: Any?
    private var observateurActivation: NSObjectProtocol?

    init(reglages: Reglages, paster: Paster) {
        self.reglages = reglages
        self.paster = paster

        // Un clic ailleurs = un curseur déplacé. Le moniteur ne voit pas les clics
        // dans nos propres fenêtres, donc un clic sur une ligne ne passe pas ici.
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
    /// programmer le travail lourd. Rend `true` seulement quand la liste avale Tab.
    func touche(_ touche: ToucheFrappee, evenement: CGEvent) -> Bool {
        let drapeaux = evenement.flags
        let commande = drapeaux.contains(.maskCommand)
        let controle = drapeaux.contains(.maskControl)
        let option = drapeaux.contains(.maskAlternate)
        let majuscule = drapeaux.contains(.maskShift)

        if touche == .tabulation {
            let lignes = panneau.modele.lignes
            if doitAccepterTab(touche, commande: commande, controle: controle,
                               option: option, majuscule: majuscule,
                               barreVisible: panneau.estVisible,
                               aDesSuggestions: autorisee && !lignes.isEmpty)
            {
                if let identifiant = lignes.first?.id,
                   let entree = entreeDeLaLigne?(identifiant) {
                    inserer(entree)
                }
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

        let motEnCours = tampon.recevoir(touche, a: ProcessInfo.processInfo.systemUptime)
        guard motEnCours else {
            oublierLeMotSiNecessaire()
            return false
        }

        // Toute touche qui laisse un mot en cours passe par la même lecture du champ :
        // le mot proposé inclut les lettres déjà présentes avant le curseur.
        rafraichirBientot()
        return false
    }

    /// Coupe la liste et oublie le mot. Appelé quand un réglage la rend muette, ou
    /// quand le panneau fn+Maj prend la main.
    func masquer() {
        oublierLeMot()
    }

    // MARK: - Autorisations

    /// Le contrôle qui ne demande pas l'accessibilité : réglages, application de
    /// devant, saisie sécurisée. Le rôle du champ se lit à part, avec le mot.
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

    /// Lit le champ (rôle et mot avant le curseur) puis décide du mot de travail.
    /// Une lecture par frappe, mais décalée et sur une file de fond : le callback du
    /// tap ne l'attend jamais. C'est ce qui fait compter les lettres déjà présentes
    /// dans le champ, par exemple le « m » restant d'un mot qu'on corrige.
    private func demanderLEtatDuChamp() {
        let buffer = tampon.mot
        guard !buffer.isEmpty else {
            panneau.masquer()
            return
        }
        generationDuMot += 1
        let jeton = generationDuMot
        let app = NSWorkspace.shared.frontmostApplication
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let etat = ChampDeTexte.etatDuChampFocalise()
            DispatchQueue.main.async {
                guard let self, self.generationDuMot == jeton else { return }
                self.autorisee = barreDeFrappeAutorisee(
                    modeActif: self.reglages.barreDeFrappeActive,
                    modePartage: self.reglages.modePartageEcran,
                    estNotreApp: app?.bundleIdentifier == Bundle.main.bundleIdentifier,
                    identifiantApp: app?.bundleIdentifier,
                    appsExclues: Set(self.reglages.appsExclues),
                    saisieSecurisee: IsSecureEventInputEnabled(),
                    roleDuChamp: etat.role)
                guard self.autorisee else {
                    self.panneau.masquer()
                    return
                }
                let mot = motDeTravail(buffer: buffer, champ: etat.fragment)
                guard !mot.isEmpty else {
                    self.panneau.masquer()
                    return
                }
                self.motAffiche = mot
                self.remplirLaListe(mot: mot)
            }
        }
    }

    // MARK: - Liste

    private func rafraichirBientot(delai: Double = 0.05) {
        // Un rafraîchissement déjà programmé suffit : on ne le remplace pas, sinon
        // une frappe continue (plus rapide que le délai) repousserait sans fin le
        // premier affichage. Le travail relit le mot au moment où il s'exécute, donc
        // il ne peut pas poser une liste périmée.
        guard travailEnAttente == nil else { return }
        let travail = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.travailEnAttente = nil
            self.demanderLEtatDuChamp()
        }
        travailEnAttente = travail
        DispatchQueue.main.asyncAfter(deadline: .now() + delai, execute: travail)
    }

    private func remplirLaListe(mot: String) {
        guard autorisee,
              reglages.barreDeFrappeActive,
              !reglages.modePartageEcran,
              reglages.suggestionsDictionnaire || reglages.suggestionsHistorique,
              !mot.isEmpty else {
            panneau.masquer()
            return
        }
        filtrer?(mot)
        // Une liste vide ne mérite pas un grand panneau : on ne couvre pas l'écran
        // avec « Aucun résultat ».
        guard !panneau.modele.lignes.isEmpty else {
            panneau.masquer()
            return
        }
        panneau.afficher()
        programmerLeMasquage()
    }

    private func programmerLeMasquage() {
        masquage?.invalidate()
        masquage = Timer.scheduledTimer(withTimeInterval: 8, repeats: false) { [weak self] _ in
            self?.oublierLeMot()
        }
    }

    // MARK: - Insertion

    /// Insère l'entrée choisie à la place du mot suivi. Appelé par Tab (première
    /// ligne) et par le clic sur une ligne, depuis l'assemblage.
    func inserer(_ entree: ClipItem) {
        let mot = motAffiche
        guard !mot.isEmpty, !entree.searchText.isEmpty else { return }
        let jeton = generationDuMot
        panneau.masquer()

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let reel = ChampDeTexte.dernierFragmentAvantLeCurseur()
            DispatchQueue.main.async {
                guard let self, self.generationDuMot == jeton else { return }
                // La règle de remplacement vit dans `ReglesBarre.swift`, pure et
                // testée : correspondance exacte, ou repli sur le mot suivi quand
                // l'accessibilité publie autre chose (terminal, plage en retard).
                guard let longueur = longueurARemplacer(champ: reel, tampon: mot) else { return }
                if let reel, !reel.isEmpty, cleDeRecherche(reel) != cleDeRecherche(mot) {
                    journal.alerte("barre", "champ différent du mot suivi dans "
                        + "\(Paster.appDeDevant()) (champ \(reel.count) caractères, "
                        + "mot \(mot.count)), repli sur le mot suivi")
                }
                self.tampon.reinitialiser()
                self.generationDuMot += 1
                self.motAffiche = ""
                self.travailEnAttente?.cancel()
                self.masquage?.invalidate()
                self.masquage = nil
                self.paster.remplacer(par: entree.searchText, effacer: longueur)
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
        motAffiche = ""
        autorisee = false
        masquage?.invalidate()
        masquage = nil
        panneau.masquer()
    }
}
