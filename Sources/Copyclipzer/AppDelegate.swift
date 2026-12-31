import AppKit
import Carbon.HIToolbox
import Combine
import IOKit

/// Assemble les modules du projet, et c'est le seul fichier qui les connaît tous. Il ne
/// décide rien : chaque règle vit dans le module pur qui la porte, ce qui est la raison
/// pour laquelle ce fichier n'est couvert par aucun test et doit donc rester aussi mince
/// que possible.
///
/// Toutes les dépendances sont des PROPRIÉTÉS, jamais des variables locales de
/// `applicationDidFinishLaunching`. Plusieurs ne sont retenues par personne d'autre.
/// `NSApp` retient bien le `NSPanel`, mais rien ne retient l'enveloppe `OverlayPanel`,
/// qui porte le `NSHostingView`, le modèle et l'abonnement à `objectWillChange` : en
/// variable locale, le panneau resterait affiché et figé sur son premier contenu, sans
/// que rien ne le signale. `EventTap` est pire : CoreGraphics reçoit un
/// `passUnretained(self)`, donc la boucle d'exécution garde la source et le port Mach
/// alors que plus rien ne garde l'objet, et le callback déréférence un pointeur mort à la
/// frappe suivante.
final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Références fortes tenues pour toute la durée de vie de l'application. Voir le
    /// commentaire de la classe : ce n'est pas de la prudence de principe, plusieurs de
    /// ces objets échouent en silence sans elles.
    private var store: Store!
    private var capture: CaptureService!
    private var tap: EventTap!
    private var paster: Paster!
    /// La barre de suggestions qui paraît pendant la frappe, et la fenêtre de gestion
    /// du dictionnaire personnel. Toutes deux retenues ici : rien d'autre ne les garde.
    private var barreDeFrappe: BarreDeFrappeControleur!
    private var fenetreDictionnaire: FenetreDictionnaire!
    private var overlay: OverlayPanel!
    private var statusItem: NSStatusItem!

    /// Le panneau de recherche et son modèle, qui remplacent le menu de barre. C'est lui
    /// qui corrige le bug de focus : le champ vit dans un panneau clavier ordinaire, donc
    /// rien ne le retire entre deux frappes. Voir `RecherchePanel`.
    private var recherchePanel: RecherchePanel!
    private let rechercheModel = RechercheModel()
    /// Les entrées actuellement affichées dans le panneau, par identifiant. Le modèle ne
    /// porte que `LigneDeMenu`, de quoi dessiner ; l'entrée complète se relit ici au
    /// moment de coller, d'épingler ou de supprimer.
    private var entreesDuPanneau: [String: ClipItem] = [:]
    /// Les entrées de la liste de frappe, dictionnaire compris. La liste n'affiche
    /// que les textes, mais la carte porte aussi les entrées du dictionnaire.
    private var entreesDuPanneauFrappe: [String: ClipItem] = [:]
    /// Abonnement à la sélection du panneau de recherche. Gardé vivant par l'assemblage,
    /// comme celui d'`OverlayPanel` : sans cette référence, l'abonnement serait libéré à
    /// la sortie de la portée et l'aperçu ne suivrait plus jamais les flèches.
    private var abonnementApercuRecherche: AnyCancellable?

    /// Les préférences, pilotées depuis le menu de l'engrenage du panneau.
    private let reglages = Reglages.shared
    /// Applique les réglages (exclusions, taille, rétention) dès qu'une préférence change.
    /// Remplace la closure que portait l'ancienne fenêtre de réglages.
    private var abonnementReglages: AnyCancellable?

    /// Les valeurs proposées dans les sous-menus de réglages. Des préréglages, parce qu'un
    /// menu ne peut pas accueillir un stepper ni un enregistreur de raccourci.
    private let taillesProposees = [100, 250, 500, 1000, 2000, 5000]
    private let retentionsProposees = [0, 7, 14, 30, 90]
    /// La fenêtre de choix du raccourci d'ouverture, imposée tant qu'aucun n'est choisi.
    private let fenetreRaccourci = FenetreRaccourci()
    /// Sparkle. Créé au lancement, gardé vivant ici comme le reste des dépendances.
    private var miseAJour: MiseAJour!

    /// UN seul panneau d'aperçu pour le geste Cmd maintenu. Voir `ApercuPanel`.
    private let apercu = ApercuPanel()
    /// Le moniteur de clic extérieur, vivant seulement pendant que le geste est figé.
    private var moniteurDeClic: Any?
    /// Le moniteur de mouvement, vivant seulement tant que le panneau est affiché et pas
    /// encore figé. Voir `surveillerLeMouvement()`.
    private var moniteurDeMouvement: Any?

    /// L'état du geste. `count` est relu au V qui ouvre, et à lui seul, voir `traiter`.
    private var machine = HotKeyMachine(count: 0)

    /// Numéro du geste en cours, pour que l'affichage différé sache s'il est périmé.
    ///
    /// Incrémenté à chaque ouverture ET à chaque fermeture, quelle qu'en soit la cause.
    /// Sans lui, le report serait pire que pas de report du tout : le panneau apparaîtrait
    /// APRÈS le collage, sur un geste déjà refermé, et resterait à l'écran jusqu'au geste
    /// suivant. C'est le mode d'échec propre à tout affichage différé.
    private var generationDuGeste = 0

    /// Le seul objet partagé entre l'assemblage et l'overlay du geste. `OverlayPanel` s'y
    /// abonne dans son `init`, donc toute mutation faite ici se voit à l'écran.
    private let model = OverlayModel()

    /// Le chien de garde du geste : vivant seulement pendant que le geste est ouvert. Voir
    /// `surveillerLeRelachementDeCmd()`.
    private var chienDeGarde: Timer?
    /// Ticks consécutifs où le chien de garde a vu Cmd relâché. Voir son corps.
    private var relachementsVus = 0
    /// Relance du démarrage du tap quand le système l'a refusé alors que l'accessibilité
    /// est accordée. Voir `demarrerTap()`.
    private var relanceDuTap: Timer?
    /// Le sondage de la saisie sécurisée, qui coupe le tap sans rien dire. Voir
    /// `surveillerLaSaisieSecurisee()`.
    private var sondageSaisieSecurisee: Timer?
    private var saisieSecuriseeActive = false

    func applicationDidFinishLaunching(_: Notification) {
        // Le journal d'abord : tout ce qui suit peut échouer, et c'est précisément ce qu'il
        // doit voir. Le mode détaillé est relu dans les préférences, il survit au relancement.
        journal.configurer(dossier: Journal.dossierParDefaut)
        appliquerLaLangueDAffichage()
        journal.info("demarrage", "langue de l'interface : \(bundleDeLangue.preferredLocalizations.first ?? "?") "
            + "(système : \(Locale.preferredLanguages.first ?? "?"))")
        journal.detaille = UserDefaults.standard.bool(forKey: Self.cleJournalDetaille)
        journalDeDemarrage()

        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask)[0]
            .appendingPathComponent("Copyclipzer")
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)

        // `try!` assumé, et c'est le seul du projet. Une application dont la base refuse
        // de s'ouvrir n'a rien à offrir : tout le reste du montage en dépend et échouerait
        // de toute façon, plus tard et plus obscurément. L'erreur part au journal AVANT
        // l'arrêt, sinon le plantage ne dirait jamais pourquoi.
        let cheminDeLaBase = support.appendingPathComponent("history.sqlite").path
        do {
            store = try Store(path: cheminDeLaBase)
        } catch {
            journal.erreur("demarrage", "la base refuse de s'ouvrir (\(cheminDeLaBase)) : \(error)")
            journal.vider()
            fatalError("Copyclipzer : base illisible : \(error)")
        }
        journal.info("demarrage", "base ouverte, \(journal.essayer("store", "comptage") { try store.count() } ?? -1) entrées")
        let binaireGitleaks = LocalisationGitleaks.binaireEmbarque()
            ?? LocalisationGitleaks.binaireDuSysteme()
        if let binaireGitleaks {
            journal.info("secrets", "moteur Gitleaks : \(binaireGitleaks.path), filtre "
                + "\(reglages.filtrerSecrets ? "ACTIF" : "désactivé")")
        } else {
            journal.alerte("secrets", "binaire Gitleaks introuvable, le filtre de secrets est inopérant")
        }
        capture = CaptureService(pasteboard: SystemPasteboard(), store: store,
                                 policy: CapturePolicy(blockedBundleIDs: Set(reglages.appsExclues)),
                                 deviceID: Host.current().localizedName ?? "mac",
                                 detecteur: DetecteurGitleaks(binaire: binaireGitleaks),
                                 filtreSecretsActif: reglages.filtrerSecrets)
        // OCR à CHAUD : une image copiée pendant que l'app tourne est OCRisée aussitôt, en
        // tâche de fond, pour devenir cherchable sans attendre le rattrapage du prochain
        // démarrage. Même pipeline que `rattraperLOCR`, déclenché par la capture.
        capture.onImageCapturee = { [weak self] id, octets in
            DispatchQueue.global(qos: .utility).async {
                let debut = Date()
                let texte = SystemPasteboard.texteOCR(octets)
                journal.info("ocr", "image OCRisée en \(millisecondesDepuis(debut)) ms, "
                    + "\(texte?.count ?? 0) caractères reconnus")
                journal.essayer("store", "écriture du texte OCR") {
                    try self?.store.definirTexteRecherche(id, texte ?? "")
                }
                DispatchQueue.main.async {
                    guard let self else { return }
                    // L'OCR vient de finir. On reflète son texte dans l'entrée en cache et,
                    // si le panneau est ouvert, on rafraîchit l'aperçu : le texte reconnu
                    // apparaît tout seul à côté de l'image, sans rouvrir le panneau.
                    self.entreesDuPanneau[id]?.searchText = texte ?? ""
                    if self.recherchePanel.estVisible {
                        self.rafraichirLApercuDeLaRecherche()
                    }
                }
            }
        }
        // `capture:` n'a volontairement pas de valeur par défaut. Sans lui, notre propre
        // écriture dans le presse-papiers revient en base : coller une entrée RTF en texte
        // brut n'écrit que `searchText`, le hash diffère de l'original, et l'historique
        // gagne un doublon à chaque collage.
        paster = Paster(store: store, capture: capture)
        // Le panneau de liste pendant la frappe et la fenêtre du dictionnaire sont
        // créés après le colleur : la liste insère par lui, et la fenêtre écrit dans
        // la même base que l'historique.
        barreDeFrappe = BarreDeFrappeControleur(reglages: reglages, paster: paster)
        barreDeFrappe.filtrer = { [weak self] mot in self?.remplirLaListeDeFrappe(mot) }
        barreDeFrappe.entreeDeLaLigne = { [weak self] identifiant in
            self?.entreesDuPanneauFrappe[identifiant]
        }
        // Le clic sur une ligne de la liste de frappe insère son texte à la place du
        // mot suivi, exactement comme Tab sur la première ligne.
        barreDeFrappe.panneau.modele.onValider = { [weak self] identifiant, _ in
            guard let self, let entree = self.entreesDuPanneauFrappe[identifiant] else { return }
            self.barreDeFrappe.inserer(entree)
        }
        fenetreDictionnaire = FenetreDictionnaire(store: store)
        overlay = OverlayPanel(model: model)
        recherchePanel = RecherchePanel(model: rechercheModel)
        // Les réglages vivent dans le menu de l'engrenage du panneau, plus dans une fenêtre.
        // Ce qui déclenchait `appliquerReglages` depuis la fenêtre devient un abonnement aux
        // changements de préférences. `DispatchQueue.main.async` pour lire la valeur APRÈS
        // qu'elle soit appliquée (`objectWillChange` précède la mutation).
        abonnementReglages = reglages.objectWillChange.sink { [weak self] in
            DispatchQueue.main.async { self?.appliquerReglages() }
        }
        brancherLePanneauDeRecherche()
        brancherLApercuDuPanneauDeRecherche()
        brancherLaSourisDuGeste()

        capture.start(interval: 0.5)
        installerLIconeDeBarre()
        LoginItem.assurerAuLancement()

        // Deux contrats se croisent dans ces lignes, et cet ordre est le seul qui les
        // respecte tous les deux.
        //
        // 1. `Permissions.surveiller` exige le thread principal ET une boucle d'exécution
        //    démarrée, parce qu'elle pose un `Timer.scheduledTimer` qui s'inscrit sur la
        //    boucle du thread appelant. `applicationDidFinishLaunching` part de
        //    `NSApplication.run()`, sur le thread principal, et la boucle principale
        //    tourne dès que cette méthode rend la main : le timer se déclenchera.
        //
        // 2. `demarrerTap()` n'a QU'UN seul site d'appel, celui-ci. `surveiller` rappelle
        //    IMMÉDIATEMENT son callback quand l'autorisation est déjà accordée, donc
        //    démarrer le tap ici puis le confier à `surveiller` l'ouvrirait deux fois sur
        //    le cas le plus courant, celui du deuxième lancement.
        Permissions.surveiller { [weak self] _ in
            self?.demarrerTap()
        }
        if !Permissions.accessibiliteAccordee {
            Permissions.demander()
        }

        appliquerReglages()
        rattraperLesVignettes()
        rattraperLOCR()
        demarrerLesMisesAJour()
        surveillerLaSaisieSecurisee()
        exigerUnRaccourci()
    }

    /// Le raccourci qui agit, relu par le tap à chaque événement. Voir `raccourciEnVigueur`.
    private var raccourciEnVigueurMaintenant: RaccourciDOuverture? {
        raccourciEnVigueur(choix: reglages.raccourci, choixEnCours: fenetreRaccourci.estOuverte)
    }

    /// Le choix du raccourci est obligatoire (demandé le 2026-11-08) : tant que les
    /// réglages n'en portent aucun, la fenêtre s'ouvre à chaque lancement et ne se ferme
    /// pas sans lui. Le choix validé s'applique aussitôt, le tap le relit à chaque frappe.
    private func exigerUnRaccourci() {
        fenetreRaccourci.onChoisi = { [weak self] choix in
            self?.reglages.raccourci = choix
            self?.rafraichirLesReglagesDuMenu()
        }
        if reglages.raccourci == nil {
            fenetreRaccourci.afficher(actuel: nil)
        }
    }

    func applicationWillTerminate(_: Notification) {
        journal.info("demarrage", "arrêt de Copyclipzer")
        journal.vider()
    }

    /// Trace les passages en saisie sécurisée, et QUI la tient.
    ///
    /// Quand une application active la saisie sécurisée (un champ de mot de passe, le
    /// « Secure Keyboard Entry » d'un terminal, un gestionnaire de mots de passe), macOS
    /// cesse de livrer les frappes aux taps. Le geste Cmd et la capture instantanée de
    /// Cmd-C se taisent alors sans erreur nulle part, et certaines applications oublient
    /// de la relâcher. Sans cette trace, « Cmd ne marche plus » n'a pas de cause visible.
    /// Sondé toutes les deux secondes : `IsSecureEventInputEnabled` ne coûte rien, et seul
    /// un CHANGEMENT écrit une ligne.
    private func surveillerLaSaisieSecurisee() {
        sondageSaisieSecurisee = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let active = IsSecureEventInputEnabled()
            guard active != saisieSecuriseeActive else { return }
            saisieSecuriseeActive = active
            if active {
                let pid = AppDelegate.pidDeLaSaisieSecurisee()
                let app = pid.flatMap { NSRunningApplication(processIdentifier: $0) }
                let qui = app.map { "\($0.localizedName ?? "?") (\($0.bundleIdentifier ?? "?"), pid \($0.processIdentifier))" }
                    ?? pid.map { "pid \($0)" } ?? "processus inconnu"
                journal.alerte("clavier", "saisie sécurisée ACTIVÉE par \(qui) : le geste Cmd et "
                    + "la capture instantanée de Cmd-C sont muets tant qu'elle dure")
            } else {
                journal.info("clavier", "saisie sécurisée désactivée, le geste Cmd répond de nouveau")
            }
        }
    }

    /// Le processus qui tient la saisie sécurisée, lu dans le registre IOKit, là où
    /// WindowServer le publie (`kCGSSessionSecureInputPID` de `IOConsoleUsers`). Aucune
    /// API publique ne le donne autrement.
    private static func pidDeLaSaisieSecurisee() -> pid_t? {
        let racine = IORegistryGetRootEntry(kIOMainPortDefault)
        defer { IOObjectRelease(racine) }
        guard let brut = IORegistryEntryCreateCFProperty(racine, "IOConsoleUsers" as CFString,
                                                         kCFAllocatorDefault, 0)?.takeRetainedValue(),
              let utilisateurs = brut as? [[String: Any]] else { return nil }
        for utilisateur in utilisateurs {
            if let pid = utilisateur["kCGSSessionSecureInputPID"] as? Int {
                return pid_t(pid)
            }
        }
        return nil
    }

    /// Démarre Sparkle, qui vérifie aussitôt puis toutes les six heures
    /// (`SUScheduledCheckInterval`). Son état allume la pastille du panneau : version
    /// disponible, ou déjà téléchargée et prête à installer.
    private func demarrerLesMisesAJour() {
        miseAJour = MiseAJour()
        miseAJour.onEtat = { [weak self] version, prete in
            self?.rechercheModel.majDisponible = version
            self?.rechercheModel.majPrete = prete
        }
    }

    /// Clé des préférences du journal détaillé, basculé depuis le menu de l'icône.
    static let cleJournalDetaille = "journalDetaille"

    /// Les faits qui expliquent, après coup, presque toutes les pannes signalées : quelle
    /// version tourne, depuis quel bundle (le piège du doublon de bundle, voir
    /// docs/CERTIFICAT-LOCAL.md), avec quelle disposition de clavier (le geste lisait les
    /// touches en QWERTY), quelle répétition de touche, et si l'accessibilité est accordée.
    private func journalDeDemarrage() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let systeme = ProcessInfo.processInfo.operatingSystemVersionString
        let hiToolbox = UserDefaults(suiteName: "com.apple.HIToolbox")
        let disposition = hiToolbox?.string(forKey: "AppleCurrentKeyboardLayoutInputSourceID") ?? "inconnue"
        let globales = UserDefaults.standard
        let repetition = "\(globales.object(forKey: "InitialKeyRepeat") ?? "défaut")"
            + "/\(globales.object(forKey: "KeyRepeat") ?? "défaut")"
        journal.info("demarrage", "Copyclipzer \(version) (\(build)) sur macOS \(systeme), "
            + "pid \(ProcessInfo.processInfo.processIdentifier)")
        journal.info("demarrage", "bundle \(Bundle.main.bundleIdentifier ?? "aucun (binaire nu)") "
            + "à \(Bundle.main.bundlePath)")
        journal.info("demarrage", "clavier \(disposition), répétition \(repetition), "
            + "accessibilité \(Permissions.accessibiliteAccordee ? "accordée" : "NON accordée")")
    }

    /// Unique site d'appel de `EventTap.start()`, voir le point 2 ci-dessus.
    private func demarrerTap() {
        journal.info("permission", "accessibilité accordée, démarrage du tap")
        // `[weak self]` sur les TROIS fermetures. Le délégué retient le tap et le tap
        // retient ses fermetures : les capturer fortement fermerait le cycle, le `deinit`
        // d'`EventTap` ne s'exécuterait jamais, et les quatre gestes qu'il porte
        // (désactiver, retirer de la boucle, invalider le port, relâcher) ne se feraient
        // jamais non plus. Le filet de sécurité serait présent dans le code et absent à
        // l'exécution.
        tap = EventTap(
            onInput: { [weak self] input in self?.traiter(input) ?? false },
            onCopyShortcut: { [weak self] in self?.capture.captureNow() },
            // Le raccourci global ouvre le panneau de recherche. `afficher()` fait déjà
            // `NSApp.activate(ignoringOtherApps: true)`, donc le panneau devient clavier :
            // c'est l'avantage mesuré sur le clic d'icône, qui pouvait le laisser non clé.
            //
            // Renvoyé au tour de boucle suivant, hors du callback du tap : `afficher()`
            // relit jusqu'à cinq cents entrées vignettes comprises et pose une fenêtre, de
            // quoi dépasser le délai que macOS accorde au tap, qui le coupe alors
            // (`tapDisabledByTimeout`) et laisse filer les frappes suivantes sans nous.
            onRaccourciGlobal: { [weak self] in
                DispatchQueue.main.async {
                    self?.barreDeFrappe.masquer()
                    self?.recherchePanel.afficher()
                }
            },
            // fn+Maj, au relâchement (voir `AccordFnMaj`). BASCULE et non ouverture seule,
            // comme le clic sur l'icône : un second accord ferme le panneau et rend le focus
            // (demandé le 2026-11-02). Renvoyé hors du callback pour la même raison que le
            // raccourci global, et coupé par le réglage.
            onAccordFnMaj: { [weak self] in
                guard let self, self.raccourciEnVigueurMaintenant?.estAccordFnMaj == true else { return }
                journal.info("raccourci", "fn+Maj : bascule du panneau")
                DispatchQueue.main.async {
                    self.barreDeFrappe.masquer()
                    self.recherchePanel.basculer()
                }
            },
            // L'état vivant, relu par le tap à chaque événement. Il n'a qu'un usage :
            // effacer la capture de Cmd-C et Cmd-X pendant que l'overlay est ouvert, où X
            // épingle. Le repli `.inactif` couvre le seul cas où `self` est parti.
            etatDuGeste: { [weak self] in self?.machine.etat ?? .inactif },
            // Le raccourci vivant, relu comme l'état : changer le réglage prend effet sans
            // relancer le tap. nil quand aucune combinaison n'agit : fn+Maj choisi, choix
            // pas encore fait, ou fenêtre de choix ouverte.
            raccourciGlobal: { [weak self] in self?.raccourciEnVigueurMaintenant?.combinaison },
            // La barre de frappe, nourrie de chaque frappe ordinaire. Elle rend vrai
            // quand elle avale Tab, c'est-à-dire quand elle propose une suggestion.
            onFrappe: { [weak self] touche, evenement in
                self?.barreDeFrappe.touche(touche, evenement: evenement) ?? false
            }
        )
        // `EventTap.start()` échoue si l'accessibilité n'est pas accordée : le geste Cmd ne
        // marche alors pas, mais le reste de l'application (capture, panneau) tourne.
        //
        // L'échec ne passe plus en silence (le tap le journalise), et il se RETENTE.
        // `surveiller` ne rappelle qu'une fois, au premier « accordé » : un refus à cet
        // instant précis, une signature que TCC n'a pas encore réconciliée par exemple,
        // laissait le geste mort jusqu'au relancement. Toutes les cinq secondes, tant
        // qu'il n'a pas démarré.
        guard !tap.start() else { return }
        relanceDuTap?.invalidate()
        relanceDuTap = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] minuteur in
            guard let self, tap.start() else { return }
            minuteur.invalidate()
            relanceDuTap = nil
        }
    }

    /// Traduit une sortie de la machine en gestes sur l'interface, et rend `true` quand
    /// l'événement doit être AVALÉ. Le tap applique cette réponse telle quelle, c'est elle
    /// qui empêche le « 3 » de s'écrire dans le document pendant qu'il sélectionne la
    /// troisième entrée.
    private func traiter(_ input: HotKeyInput) -> Bool {
        // Réaccord AVANT de soumettre l'entrée. Tout le bornage de la machine
        // (`min(index + 1, count - 1)`, `cible < count`, le `guard count > 0` qui refuse
        // d'ouvrir sur une liste vide) porte sur `count` : le mettre à jour après
        // `recevoir` bornerait sur l'historique tel qu'il était au geste précédent, et la
        // toute première ouverture bornerait sur zéro.
        //
        // Le QUAND est une règle pure, pas un `if` posé ici : ce fichier n'est couvert par
        // aucun test. Depuis le 2026-08-26, c'est le V qui ouvre, et lui seul, au lieu de
        // chaque `.modificateurDown` devenu chaque appui sur Cmd.
        if doitRelireLeCompte(etat: machine.etat, input: input) {
            machine.count = (try? store.recent(limit: 9).count) ?? 0
        }
        let etatAvant = machine.etat
        let (sortie, consomme) = machine.recevoir(input)
        // La trace fine de chaque entrée, en mode détaillé seulement. Elle ne voit que ce
        // que la machine voit, donc des raccourcis Cmd, jamais une frappe ordinaire : le
        // tap relaie tout ce qui n'a pas Cmd avant même d'appeler `onInput`.
        journal.detail("geste", "\(etatAvant) + \(input) -> \(sortie)\(consomme ? ", avalé" : "") "
            + "-> \(machine.etat), index \(machine.index)/\(machine.count)")

        // Aucun `overlay.rafraichir()` dans ce `switch`, et ce n'est pas un oubli :
        // `OverlayPanel` s'abonne à `model.objectWillChange` dans son `init` et se
        // réaccorde seul au tour de boucle suivant. Toute mutation de `model` ci-dessous
        // déclenche donc le réaccord.
        switch sortie {
        case .ouvrir:
            model.items = journal.essayer("store", "lecture des entrées du geste") {
                try store.recent(limit: 9)
            } ?? []
            model.index = 0
            model.texteBrut = false
            journal.info("geste", "ouvert sur \(model.items.count) entrées")
            surveillerLeRelachementDeCmd()
            // L'ouverture LOGIQUE est immédiate, l'affichage attend. Depuis que le geste
            // s'arme sur Cmd, l'overlay s'ouvre à chaque Cmd-V, donc des dizaines de fois
            // par jour : sans ce report il clignoterait à chacun. Cmd relâché avant le
            // délai, le panneau n'a jamais été montré et l'utilisateur ne voit rien. Le
            // collage, lui, n'est pas retardé : il part au relâchement dans tous les cas.
            generationDuGeste += 1
            let generation = generationDuGeste
            DispatchQueue.main.asyncAfter(deadline: .now() + delaiAvantAffichage) { [weak self] in
                guard let self, self.generationDuGeste == generation else { return }
                self.overlay.afficher()
                self.rafraichirLApercuDuGeste()
                self.surveillerLeMouvement()
            }
        case .deplacer, .allerA:
            model.index = machine.index
            // L'aperçu suit la sélection au CLAVIER, pas la souris : maintenir Cmd et
            // appuyer V plusieurs fois fait défiler l'aperçu à droite du panneau.
            rafraichirLApercuDuGeste()
        case .basculerTexteBrut:
            model.texteBrut = machine.texteBrut
        case .basculerEpingle:
            // X épingle ou désépingle la sélection du geste maintenu. `Store.setPinned`
            // existe désormais : l'ancien no-op devenait un vrai manque alors que la
            // colonne `pinned` et la vue étaient prêtes. Même chemin que l'épingle à la
            // souris et que le panneau de recherche.
            if model.index < model.items.count {
                let entree = model.items[model.index]
                journal.essayer("store", "épinglage depuis le geste") {
                    try store.setPinned(entree.id, !entree.pinned)
                }
                model.items = journal.essayer("store", "relecture après épinglage") {
                    try store.recent(limit: 9)
                } ?? []
                rafraichirLApercuDuGeste()
            }
        case .fermer:
            journal.info("geste", input == .clicExterieur
                ? "fermé par un clic hors du panneau figé, rien n'est collé"
                : "fermé par Échap, rien n'est collé")
            fermerLePanneau()
        case let .coller(index, brut):
            journal.info("geste", "collage de l'entrée de rang \(index + 1)\(brut ? " en texte brut" : "")")
            fermerLePanneau()
            // Pas de `DispatchQueue.main.async` ici. `Paster.coller` renvoie déjà le
            // travail sur la boucle principale, de l'intérieur, précisément pour que le
            // site d'appel ne puisse pas oublier de le faire.
            if index < model.items.count {
                paster.coller(model.items[index], texteBrut: brut)
            } else {
                journal.alerte("geste", "rang \(index + 1) hors liste (\(model.items.count) entrées), rien collé")
            }
        case .collerNatif:
            // L'utilisateur a relâché Cmd sans rien choisir : ce n'était pas un geste
            // Copyclipzer, c'était un Cmd-V. On lui rend le sien, à l'identique, et le
            // presse-papiers n'est ni lu ni écrit. Voir `Paster.reposerCollageNatif`.
            journal.detail("geste", "Cmd-V natif reposé")
            fermerLePanneau()
            Paster.reposerCollageNatif()
        case .collerNatifPuisRejouer:
            // Un raccourci Cmd enchaîné sur un Cmd-V, sans navigation : le collage natif
            // d'abord, puis la frappe, que le tap a avalée et que l'on rejoue dans l'ordre.
            // Seul son code de touche part au journal : c'est un raccourci, pas du texte.
            let touche = tap?.evenementEnCours?.getIntegerValueField(.keyboardEventKeycode) ?? -1
            journal.info("geste", "raccourci Cmd enchaîné sur Cmd-V (touche \(touche)) : "
                + "collage natif puis touche rejouée")
            fermerLePanneau()
            Paster.reposerCollageNatifPuisRejouer(tap?.evenementEnCours?.copy())
        case let .supprimer(index):
            // La machine a DÉJÀ recalé `count` et `index` : il ne reste qu'à supprimer en
            // base et à relire.
            if index < model.items.count {
                let id = model.items[index].id
                journal.essayer("store", "suppression depuis le geste") { try store.delete(id) }
            }
            model.items = journal.essayer("store", "relecture après suppression") {
                try store.recent(limit: 9)
            } ?? []
            model.index = min(machine.index, max(0, model.items.count - 1))
            if model.items.isEmpty {
                fermerLePanneau()
            } else {
                rafraichirLApercuDuGeste()
            }
        case .rien:
            break
        }
        return consomme
    }

    /// Referme l'overlay du geste ET périme l'affichage différé qui pourrait encore être
    /// en vol. Les deux gestes vont ensemble : `masquer()` seul laisserait le report
    /// s'exécuter juste après, sur un geste déjà terminé.
    private func fermerLePanneau() {
        generationDuGeste += 1
        overlay.masquer()
        apercu.masquer()
        arreterLaSurveillanceDuClic()
        arreterLaSurveillanceDuMouvement()
        arreterLeChienDeGarde()
    }

    /// Le chien de garde du relâchement de Cmd, vivant du V qui ouvre jusqu'à la fermeture.
    ///
    /// Le geste ne sait se refermer que sur le `flagsChanged` du relâchement. Si le tap ne
    /// le voit pas (coupé par macOS pour lenteur, `tapDisabledByTimeout`), la machine reste
    /// ouverte : le raccourci Cmd suivant était avalé, et le prochain modificateur relâché
    /// collait au milieu d'une autre frappe. Toutes les 100 ms, on relit l'état MATÉRIEL du
    /// clavier (`hidSystemState`, ce que les doigts tiennent, et non l'état combiné que nos
    /// propres Cmd-V synthétiques colorent), et la règle pure `relachementManque` décide.
    private func surveillerLeRelachementDeCmd() {
        guard chienDeGarde == nil else { return }
        chienDeGarde = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let tenue = CGEventSource.flagsState(.hidSystemState).contains(.maskCommand)
            guard relachementManque(etat: machine.etat, commandeTenue: tenue) else {
                relachementsVus = 0
                if machine.etat == .inactif { arreterLeChienDeGarde() }
                return
            }
            // Deux constats d'affilée, 100 ms au moins, avant d'agir : un relâchement
            // ordinaire est vu par le tap en une milliseconde, et le chien de garde ne
            // doit pas lui couper la parole quand le tick tombe juste entre les deux.
            relachementsVus += 1
            guard relachementsVus >= 2 else { return }
            // Le panneau figé à la souris attend Échap ou un clic, relâcher Cmd n'y veut
            // rien dire : on laisse le geste ouvert, sans retracer à chaque tour.
            guard !machine.fige else { return }
            journal.alerte("geste", "relâchement de Cmd MANQUÉ par le tap (état \(machine.etat)), "
                + "rattrapé par le chien de garde")
            _ = traiter(.modificateurUp)
            if machine.etat == .inactif { arreterLeChienDeGarde() }
        }
    }

    private func arreterLeChienDeGarde() {
        chienDeGarde?.invalidate()
        chienDeGarde = nil
        relachementsVus = 0
    }

    /// Le trombone de SF Symbols est dessiné EN DIAGONALE, et il n'existe aucune variante
    /// droite dans le jeu de symboles. On le redresse donc à la main, à 45 degrés (valeur
    /// choisie en rendant les angles puis en les regardant). `isTemplate` est
    /// indispensable : sans lui l'icône reste noire sur une barre de menus sombre.
    private func trombonneDroit(taille: CGFloat = 18) -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: taille, weight: .regular)
        guard let base = NSImage(systemSymbolName: "paperclip",
                                 accessibilityDescription: "Copyclipzer")?
            .withSymbolConfiguration(config) else { return nil }

        let cote = max(base.size.width, base.size.height)
        let redresse = NSImage(size: NSSize(width: cote, height: cote))
        redresse.lockFocus()
        let pivot = NSAffineTransform()
        pivot.translateX(by: cote / 2, yBy: cote / 2)
        pivot.rotate(byDegrees: 45)
        pivot.translateX(by: -cote / 2, yBy: -cote / 2)
        pivot.concat()
        base.draw(in: NSRect(x: (cote - base.size.width) / 2,
                             y: (cote - base.size.height) / 2,
                             width: base.size.width,
                             height: base.size.height))
        redresse.unlockFocus()
        redresse.isTemplate = true
        return redresse
    }

    /// L'icône de la barre des menus. `LSUIElement` retire l'icône du Dock, donc c'est la
    /// seule surface visible en permanence : sans elle, pas moyen de rouvrir le panneau ni
    /// de quitter l'application autrement qu'au Moniteur d'activité.
    private func installerLIconeDeBarre() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = trombonneDroit()
        statusItem.button?.toolTip = "Copyclipzer"
        statusItem.button?.target = self
        statusItem.button?.action = #selector(iconeCliquee)
        // Clic gauche ET clic droit passent par la même action : le gauche ouvre le
        // panneau de recherche, le droit (ou Ctrl-clic) ouvre un petit menu de secours.
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        mettreAJourLIndicateurDuModePartage()
        appliquerLaVisibiliteDeLIcone()
    }

    private func appliquerLaVisibiliteDeLIcone() {
        statusItem.isVisible = !reglages.iconeMasquee
    }

    /// Relancer l'application ouvre le panneau : le filet quand l'icône est masquée.
    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        recherchePanel?.afficher()
        return false
    }

    @objc private func iconeCliquee() {
        let event = NSApp.currentEvent
        let droit = event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true
        if droit {
            afficherLeMenuDeLIcone()
        } else {
            barreDeFrappe.masquer()
            recherchePanel.basculer()
        }
    }

    /// Le menu de secours de l'icône : ouverture au démarrage, Quitter. Les réglages
    /// complets vivent désormais dans le menu de l'engrenage du panneau. Posé puis retiré
    /// aussitôt, pour que le clic gauche garde son action à lui plutôt que d'ouvrir ce menu.
    private func afficherLeMenuDeLIcone() {
        let menu = NSMenu()
        let demarrage = NSMenuItem(title: l10n("menu.ouvrir_demarrage"),
                                   action: #selector(basculerOuvertureAuDemarrage), keyEquivalent: "")
        demarrage.target = self
        demarrage.state = LoginItem.actif ? .on : .off
        menu.addItem(demarrage)

        // La barre de frappe et le dictionnaire, à portée de clic. Le mode partage
        // d'écran est ici parce que c'est le geste qu'on fait juste avant de partager.
        let dictionnaire = NSMenuItem(title: l10n("menu.dictionnaire"),
                                      action: #selector(ouvrirLeDictionnaire), keyEquivalent: "")
        dictionnaire.target = self
        menu.addItem(dictionnaire)
        let barre = NSMenuItem(title: l10n("menu.barre_de_frappe"),
                               action: #selector(basculerLaBarreDeFrappe), keyEquivalent: "")
        barre.target = self
        barre.state = reglages.barreDeFrappeActive ? .on : .off
        menu.addItem(barre)
        let partage = NSMenuItem(title: l10n("menu.mode_partage"),
                                 action: #selector(basculerLeModePartage), keyEquivalent: "")
        partage.target = self
        partage.state = reglages.modePartageEcran ? .on : .off
        menu.addItem(partage)
        let secrets = NSMenuItem(title: l10n("menu.filtrer_secrets"),
                                 action: #selector(basculerLeFiltreDeSecrets), keyEquivalent: "")
        secrets.target = self
        secrets.state = reglages.filtrerSecrets ? .on : .off
        menu.addItem(secrets)

        menu.addItem(.separator())
        // Le journal, à portée de clic : c'est lui qu'on ouvre quand « Cmd ne marche plus ».
        let afficherJournal = NSMenuItem(title: l10n("menu.afficher_journal"),
                                         action: #selector(afficherLeJournal), keyEquivalent: "")
        afficherJournal.target = self
        menu.addItem(afficherJournal)
        let detaille = NSMenuItem(title: l10n("menu.journal_detaille"),
                                  action: #selector(basculerLeJournalDetaille), keyEquivalent: "")
        detaille.target = self
        detaille.state = journal.detaille ? .on : .off
        menu.addItem(detaille)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: l10n("menu.quitter"),
                                action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    /// Bascule l'ouverture au démarrage. La case reflète l'état RÉEL au prochain affichage
    /// du menu : si l'utilisateur a décoché dans Réglages Système, c'est ce geste-là qui
    /// s'affichera.
    @objc private func basculerOuvertureAuDemarrage() {
        LoginItem.basculer()
    }

    @objc private func basculerLaBarreDeFrappe() {
        reglages.barreDeFrappeActive.toggle()
        rechercheModel.barreActive = reglages.barreDeFrappeActive
        if !reglages.barreDeFrappeActive {
            barreDeFrappe.masquer()
        }
        journal.info("barre", "barre de frappe \(reglages.barreDeFrappeActive ? "activée" : "coupée")")
    }

    @objc private func basculerLeModePartage() {
        reglages.modePartageEcran.toggle()
        rechercheModel.modePartage = reglages.modePartageEcran
        barreDeFrappe.masquer()
        mettreAJourLIndicateurDuModePartage()
        journal.info("barre", "mode partage d'écran "
            + "\(reglages.modePartageEcran ? "actif, barre muette" : "désactivé")")
    }

    /// Le même geste pour le menu de l'icône et pour l'engrenage du panneau : deux
    /// copies divergeraient à la première évolution. Le service reçoit la valeur, pas
    /// un redémarrage.
    @objc private func basculerLeFiltreDeSecrets() {
        reglages.filtrerSecrets.toggle()
        rechercheModel.filtreSecrets = reglages.filtrerSecrets
        capture.definirFiltreSecrets(reglages.filtrerSecrets)
        journal.info("secrets", "filtre de secrets "
            + "\(reglages.filtrerSecrets ? "ACTIF, les copies secrètes ne sont pas enregistrées" : "désactivé, tout est enregistré")")
    }

    @objc private func ouvrirLeDictionnaire() {
        barreDeFrappe.masquer()
        recherchePanel.masquer()
        fenetreDictionnaire.afficher()
    }

    /// Ouvre le journal dans l'application par défaut des `.log`, Console sur un Mac neuf,
    /// qui suit le fichier en direct.
    @objc private func afficherLeJournal() {
        journal.vider()
        guard let fichier = journal.fichier else { return }
        NSWorkspace.shared.open(fichier)
    }

    /// Le mode détaillé trace chaque entrée du geste. Persisté, pour qu'un bug à reproduire
    /// après un relancement soit tracé dès le démarrage.
    @objc private func basculerLeJournalDetaille() {
        journal.detaille.toggle()
        UserDefaults.standard.set(journal.detaille, forKey: Self.cleJournalDetaille)
        journal.info("journal", "mode détaillé \(journal.detaille ? "ACTIVÉ" : "désactivé")")
    }

    /// Branche les gestes du panneau de recherche sur le stockage. Le panneau ne connaît
    /// que des identifiants et des `LigneDeMenu` ; tout ce qui touche la base passe ici.
    private func brancherLePanneauDeRecherche() {
        rechercheModel.onRequete = { [weak self] requete in self?.filtrer(requete) }
        rechercheModel.onValider = { [weak self] id, texteBrut in
            guard let self, let entree = entreesDuPanneau[id] else { return }
            // Coller rend le focus à l'application d'avant PUIS colle, voir
            // `RecherchePanel.collerDans`. Un clic, Entrée ou Cmd+chiffre sur une ligne
            // colle donc dans le document où l'on était, ce qu'on attend d'un panneau de
            // recherche. `texteBrut` vient d'Option+Entrée, et de lui seul.
            recherchePanel.collerDans { [weak self] in
                self?.paster.coller(entree, texteBrut: texteBrut)
            }
        }
        rechercheModel.onEpingler = { [weak self] id in
            guard let self, let entree = entreesDuPanneau[id] else { return }
            journal.essayer("store", "épinglage depuis le panneau") { try self.store.setPinned(id, !entree.pinned) }
            filtrer(rechercheModel.requete)
        }
        rechercheModel.onSupprimer = { [weak self] id in
            guard let self else { return }
            journal.essayer("store", "suppression depuis le panneau") { try self.store.delete(id) }
            filtrer(rechercheModel.requete)
        }
        // L'action intelligente du bouton d'une ligne : la reconnaissance vit dans la
        // règle pure testée, l'exécution AppKit dans son propre geste, plus bas.
        rechercheModel.onAction = { [weak self] id in
            guard let self, let entree = entreesDuPanneau[id],
                  let action = actionPour(entree.searchText) else { return }
            executerLActionIntelligente(action)
        }
        rechercheModel.onToutSupprimer = { [weak self] in
            self?.recherchePanel.confirmer(
                l10n("confirmation.vider_tout.titre"),
                l10n("confirmation.vider_tout.info"),
                l10n("action.tout_supprimer")
            ) { [weak self] in
                journal.info("panneau", "historique vidé entièrement")
                journal.essayer("store", "tout supprimer") { try self?.store.deleteAll() }
                self?.filtrer(self?.rechercheModel.requete ?? "")
            }
        }
        rechercheModel.onSupprimerSaufEpingles = { [weak self] in
            self?.recherchePanel.confirmer(
                l10n("confirmation.vider_sauf_epingles.titre"),
                l10n("confirmation.vider_sauf_epingles.info"),
                l10n("action.supprimer")
            ) { [weak self] in
                journal.info("panneau", "historique vidé sauf les épinglées")
                journal.essayer("store", "tout supprimer sauf les épinglées") { try self?.store.deleteAllExceptPinned() }
                self?.filtrer(self?.rechercheModel.requete ?? "")
            }
        }
        rechercheModel.onOuvrirMaj = { [weak self] in
            self?.recherchePanel.masquer()
            self?.miseAJour.agir()
        }
        rechercheModel.onVerifierMaj = { [weak self] in
            self?.recherchePanel.masquer()
            self?.miseAJour.verifierMaintenant()
        }
        rechercheModel.onChoisirModeMaj = { [weak self] index in
            guard let self, let mode = MiseAJour.Mode(rawValue: index) else { return }
            self.miseAJour.mode = mode
            self.rechercheModel.modeMaj = mode.rawValue
        }
        rechercheModel.onChangerRaccourci = { [weak self] in
            guard let self else { return }
            self.barreDeFrappe.masquer()
            self.recherchePanel.masquer()
            self.fenetreRaccourci.afficher(actuel: self.reglages.raccourci)
        }
        rechercheModel.onBasculerDemarrage = { [weak self] in
            LoginItem.basculer()
            self?.rechercheModel.ouvertureAuDemarrage = LoginItem.actif
        }
        brancherLesReglagesDuMenu()
    }

    /// Exécute l'action reconnue sur le texte d'une entrée. AppKit pur, hors de la règle
    /// testable : ouvrir l'URL, copier la couleur, composer l'e-mail.
    private func executerLActionIntelligente(_ action: ActionIntelligente) {
        switch action {
        case let .ouvrirURL(url):
            NSWorkspace.shared.open(url)
        case let .copierCouleur(couleur):
            let pressePapiers = NSPasteboard.general
            pressePapiers.clearContents()
            pressePapiers.setString(couleur, forType: .string)
        case let .ecrireEmail(adresse):
            // Le schéma `mailto:` est toujours une URL valide pour une adresse déjà
            // reconnue (aucun espace), mais la construction reste sûre : ce fichier
            // ne porte aucun déréférencement forcé.
            if let url = URL(string: "mailto:" + adresse) {
                NSWorkspace.shared.open(url)
            }
        }
    }

    /// Branche l'aperçu du panneau de recherche, à côté du panneau et sur la ligne
    /// sélectionnée. Séparé de `brancherLePanneauDeRecherche` pour que cette méthode
    /// reste le seul inventaire des actions d'une ligne, court et lisible.
    ///
    /// L'abonnement porte sur `index` ET `lignes` : `index` suit les flèches, et `lignes`
    /// couvre la frappe, qui réécrit la liste et remet l'index à zéro. `receive(on:)`
    /// renvoie au tour de boucle suivant, pour lire un modèle déjà à jour et non la valeur
    /// d'avant la mutation, exactement comme `OverlayPanel` le fait sur `objectWillChange`.
    /// Le masquage passe par `recherchePanel.onMasquer`, seul point de sortie du panneau,
    /// donc aucun chemin de fermeture n'oublie de ranger l'aperçu.
    private func brancherLApercuDuPanneauDeRecherche() {
        recherchePanel.onMasquer = { [weak self] in self?.apercu.masquer() }
        recherchePanel.cadreIcone = { [weak self] in self?.statusItem.isVisible == true ? self?.statusItem.button?.window?.frame : nil }
        recherchePanel.onAffiche = { [weak self] in
            self?.rafraichirLApercuDeLaRecherche()
            self?.rechercheModel.ouvertureAuDemarrage = LoginItem.actif
            self?.rafraichirLesReglagesDuMenu()
        }
        abonnementApercuRecherche = rechercheModel.$index
            .combineLatest(rechercheModel.$lignes)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _ in self?.rafraichirLApercuDeLaRecherche() }
    }

    /// Filtrage à chaque frappe. `Store.search` rend les entrées qui correspondent,
    /// `elementsDuMenu` les ordonne (épinglées d'abord), les plafonne et les numérote.
    /// Aucune charge utile n'est lue : seul `title`, déjà en base, s'affiche. C'est le même
    /// chemin pur et testé que l'ancien menu de barre.
    private func filtrer(_ requete: String) {
        let (lignes, carte) = filtrerLesLignes(requete, modeFrappe: false)
        rechercheModel.lignes = lignes
        entreesDuPanneau = carte
        rechercheModel.index = 0
    }

    /// Remplit la liste de frappe avec le mot courant. Les deux interrupteurs de source
    /// la gouvernent : couper le dictionnaire ou l'historique retire la source de la
    /// liste, comme avant.
    private func remplirLaListeDeFrappe(_ mot: String) {
        let (lignes, carte) = filtrerLesLignes(mot, modeFrappe: true,
                                               dictionnaire: reglages.suggestionsDictionnaire,
                                               historique: reglages.suggestionsHistorique)
        entreesDuPanneauFrappe = carte
        barreDeFrappe.panneau.modele.requete = mot
        barreDeFrappe.panneau.modele.lignes = lignes
        barreDeFrappe.panneau.modele.index = 0
    }

    /// La liste commune au panneau fn+Maj et à la liste de frappe : le dictionnaire
    /// d'abord, l'historique ensuite. En mode frappe, seuls les textes sont retenus :
    /// on insère dans un champ, pas une image ni un fichier.
    private func filtrerLesLignes(_ requete: String, modeFrappe: Bool,
                                  dictionnaire: Bool = true,
                                  historique: Bool = true) -> ([LigneDeMenu], [String: ClipItem])
    {
        let entreesDico = dictionnaire
            ? (journal.essayer("store", "lecture du dictionnaire") {
                try store.dictionnaireTout()
            } ?? [])
            : []
        let lignesDico = lignesDictionnaire(entrees: entreesDico, recherche: requete,
                                            plafond: plafondDuMenu)
        var entreesHist = historique
            ? (journal.essayer("store", "recherche (\(requete.count) caractères)") {
                try store.search(requete, limit: plafondDuMenu)
            } ?? [])
            : []
        if modeFrappe {
            entreesHist = entreesHist.filter { $0.kind == .text || $0.kind == .rtf }
        }
        let lignesHist = elementsDuMenu(entrees: entreesHist, recherche: requete)
        let lignes = Array((lignesDico + lignesHist).prefix(plafondDuMenu))

        var carte = Dictionary(entreesHist.map { ($0.id, $0) },
                               uniquingKeysWith: { premier, _ in premier })
        for entree in entreesDico {
            let identifiant = "dico:" + entree.id
            carte[identifiant] = ClipItem(id: identifiant,
                                          createdAt: entree.createdAt,
                                          modifiedAt: entree.modifiedAt,
                                          deviceID: "dictionnaire", kind: .text,
                                          title: entree.motCle, searchText: entree.texte,
                                          contentHash: identifiant,
                                          byteSize: entree.texte.utf8.count,
                                          sourceBundleID: nil, pinned: false, isRemote: false)
        }
        return (lignes, carte)
    }

    /// Applique les Réglages à chaud : exclusions de capture et taille d'historique. Appelé
    /// au lancement et à chaque modification depuis la fenêtre de réglages.
    /// Prépare le menu des réglages : les listes de valeurs proposées (fixes) et les actions
    /// qui écrivent dans `Reglages`. Les valeurs cochées, elles, sont rafraîchies à chaque
    /// ouverture du panneau par `rafraichirLesReglagesDuMenu`.
    private func brancherLesReglagesDuMenu() {
        rechercheModel.taillesPossibles = taillesProposees
        rechercheModel.retentionsPossibles = retentionsProposees

        // Chaque action écrit dans `Reglages` ET reflète aussitôt la valeur dans le modèle,
        // pour que la coche du menu bouge tout de suite et non seulement à la réouverture.
        rechercheModel.onChoisirTaille = { [weak self] n in
            let valeur = tailleHistoriqueBornee(n)
            self?.reglages.tailleHistorique = valeur
            self?.rechercheModel.tailleHistorique = valeur
        }
        rechercheModel.onChoisirRetention = { [weak self] jours in
            let valeur = retentionJoursBornee(jours)
            self?.reglages.retentionJours = valeur
            self?.rechercheModel.retentionJours = valeur
        }
        // Un seul raccourci à la fois : en choisir un remplace le précédent, fn+Maj compris.
        rechercheModel.onChoisirRaccourci = { [weak self] index in
            guard let self else { return }
            let options = optionsDuMenu(choix: self.reglages.raccourci)
            guard options.indices.contains(index) else { return }
            self.reglages.raccourci = options[index]
            self.rechercheModel.raccourciActif = index
            journal.info("reglages", "raccourci d'ouverture : \(options[index].libelle)")
        }
        rechercheModel.onBasculerApp = { [weak self] identifiant in
            guard let self else { return }
            if self.reglages.appsExclues.contains(identifiant) {
                self.reglages.appsExclues.removeAll { $0 == identifiant }
            } else {
                self.reglages.appsExclues.append(identifiant)
            }
            self.rechercheModel.appsExclues = Set(self.reglages.appsExclues)
        }

        // Les quatre interrupteurs de la barre de frappe. Deux modes (normal et partage
        // d'écran) et deux sources (dictionnaire et historique), tous réversibles.
        rechercheModel.onBasculerBarre = { [weak self] in
            guard let self else { return }
            self.reglages.barreDeFrappeActive.toggle()
            self.rechercheModel.barreActive = self.reglages.barreDeFrappeActive
            if !self.reglages.barreDeFrappeActive {
                self.barreDeFrappe.masquer()
            }
            journal.info("barre", "barre de frappe \(self.reglages.barreDeFrappeActive ? "activée" : "coupée")")
        }
        rechercheModel.onBasculerModePartage = { [weak self] in
            guard let self else { return }
            self.reglages.modePartageEcran.toggle()
            self.rechercheModel.modePartage = self.reglages.modePartageEcran
            self.barreDeFrappe.masquer()
            self.mettreAJourLIndicateurDuModePartage()
            journal.info("barre", "mode partage d'écran "
                + "\(self.reglages.modePartageEcran ? "actif, barre muette" : "désactivé")")
        }
        rechercheModel.onBasculerSourceDictionnaire = { [weak self] in
            guard let self else { return }
            self.reglages.suggestionsDictionnaire.toggle()
            self.rechercheModel.sourceDictionnaire = self.reglages.suggestionsDictionnaire
        }
        rechercheModel.onBasculerSourceHistorique = { [weak self] in
            guard let self else { return }
            self.reglages.suggestionsHistorique.toggle()
            self.rechercheModel.sourceHistorique = self.reglages.suggestionsHistorique
        }
        rechercheModel.onBasculerFiltreSecrets = { [weak self] in
            self?.basculerLeFiltreDeSecrets()
        }
        rechercheModel.onBasculerIcone = { [weak self] in
            guard let self else { return }
            self.reglages.iconeMasquee.toggle()
            self.rechercheModel.iconeMasquee = self.reglages.iconeMasquee
            self.appliquerLaVisibiliteDeLIcone()
            journal.info("reglages", "icône de barre \(self.reglages.iconeMasquee ? "masquée" : "affichée")")
        }
        rechercheModel.onAfficherJournal = { [weak self] in
            self?.recherchePanel.masquer()
            self?.afficherLeJournal()
        }
        rechercheModel.onQuitter = { NSApp.terminate(nil) }
        rechercheModel.onOuvrirDictionnaire = { [weak self] in
            guard let self else { return }
            self.barreDeFrappe.masquer()
            self.recherchePanel.masquer()
            self.fenetreDictionnaire.afficher()
        }
        // Le bouton livre d'une ligne : le texte copié part dans l'éditeur du
        // dictionnaire, le raccourci proposé dans son champ. Rien n'est relu en base,
        // `searchText` est déjà en mémoire pour chaque ligne affichée.
        rechercheModel.onAjouterAuDictionnaire = { [weak self] identifiant in
            guard let self, let entree = self.entreesDuPanneau[identifiant] else { return }
            self.barreDeFrappe.masquer()
            self.recherchePanel.masquer()
            self.fenetreDictionnaire.afficher(prefill: entree.searchText)
        }
    }

    /// Reflète l'état réel des préférences dans le modèle, à chaque ouverture du panneau :
    /// valeurs cochées, et la liste des apps proposées à l'exclusion (celles en cours
    /// d'exécution plus celles déjà exclues même si fermées). L'app elle-même est écartée.
    private func rafraichirLesReglagesDuMenu() {
        rechercheModel.tailleHistorique = reglages.tailleHistorique
        rechercheModel.retentionJours = reglages.retentionJours
        let options = optionsDuMenu(choix: reglages.raccourci)
        rechercheModel.raccourcisLibelles = options.map(\.libelle)
        rechercheModel.raccourciActif = reglages.raccourci.flatMap { options.firstIndex(of: $0) } ?? -1
        rechercheModel.appsExclues = Set(reglages.appsExclues)
        rechercheModel.modeMaj = miseAJour?.mode.rawValue ?? 0
        rechercheModel.barreActive = reglages.barreDeFrappeActive
        rechercheModel.modePartage = reglages.modePartageEcran
        rechercheModel.sourceDictionnaire = reglages.suggestionsDictionnaire
        rechercheModel.sourceHistorique = reglages.suggestionsHistorique
        rechercheModel.filtreSecrets = reglages.filtrerSecrets
        rechercheModel.iconeMasquee = reglages.iconeMasquee

        var vus = Set<String>()
        var apps: [AppExcluable] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier,
                  vus.insert(id).inserted else { continue }
            apps.append(AppExcluable(id: id, nom: app.localizedName ?? id))
        }
        for id in reglages.appsExclues where !vus.contains(id) {
            apps.append(AppExcluable(id: id, nom: id))
        }
        rechercheModel.appsExcluables = apps.sorted {
            $0.nom.localizedCaseInsensitiveCompare($1.nom) == .orderedAscending
        }
    }

    private func appliquerReglages() {
        capture.definirBundlesExclus(Set(reglages.appsExclues))
        capture.definirFiltreSecrets(reglages.filtrerSecrets)
        journal.info("reglages", "taille \(reglages.tailleHistorique), rétention \(reglages.retentionJours) j, "
            + "\(reglages.appsExclues.count) app(s) exclue(s), raccourci \(reglages.raccourci?.libelle ?? "non choisi")")
        journal.essayer("store", "purge par le nombre") { try store.purge(keeping: reglages.tailleHistorique) }
        // Rétention par le temps. 0 désactive : on n'appelle pas `purgerAvant` du tout,
        // sinon un seuil calculé sur 0 jour emporterait tout l'historique non épinglé.
        if reglages.retentionJours > 0 {
            let seuil = Date().timeIntervalSince1970 - Double(reglages.retentionJours) * 86400
            journal.essayer("store", "purge par l'âge") { try store.purgerAvant(seuil) }
        }
        // Un réglage peut couper la barre alors qu'elle est ouverte : on la range tout
        // de suite, sans attendre la frappe suivante. L'indicateur de partage suit.
        if !reglages.barreDeFrappeActive || reglages.modePartageEcran {
            barreDeFrappe?.masquer()
        }
        mettreAJourLIndicateurDuModePartage()
    }

    /// L'icône de la barre des menus s'assombrit en mode partage d'écran. C'est le seul
    /// rappel visible que la barre est muette, et il évite de croire à une panne.
    private func mettreAJourLIndicateurDuModePartage() {
        guard let bouton = statusItem?.button else { return }
        bouton.appearsDisabled = reglages.modePartageEcran
        bouton.toolTip = reglages.modePartageEcran
            ? l10n("icone.partage_actif")
            : "Copyclipzer"
    }

    /// Branche les deux gestes souris de l'overlay du geste Cmd sur la machine.
    ///
    /// La souris est le SEUL point d'entrée du produit qui ne passe pas par le tap
    /// clavier. Elle passe quand même par la machine, et non par des `if` posés ici : figer
    /// le geste et recaler l'index après une suppression sont des règles, et ce fichier
    /// n'est couvert par aucun test.
    private func brancherLaSourisDuGeste() {
        model.onEpingler = { [weak self] rang in
            guard let self, rang < model.items.count else { return }
            let entree = model.items[rang]
            journal.essayer("store", "épinglage à la souris") { try self.store.setPinned(entree.id, !entree.pinned) }
            model.items = journal.essayer("store", "relecture après épinglage") { try self.store.recent(limit: 9) } ?? []
            rafraichirLApercuDuGeste()
        }
        model.onSupprimer = { [weak self] rang in
            guard let self else { return }
            // Par la machine, qui recale `count` et `index`, et non par un `store.delete`
            // direct : voir le commentaire de `.supprimerLaSelection`.
            if rang != machine.index {
                _ = traiter(.key(.digit(rang + 1)))
            }
            _ = traiter(.supprimerLaSelection)
        }
    }

    /// Fige le geste au premier MOUVEMENT de souris au-dessus du panneau ouvert.
    ///
    /// Remplace le `onHover` de la vue, qui était faux. L'overlay s'ouvre au CENTRE de
    /// l'écran, donc très souvent sous un curseur immobile, et un `onHover` SwiftUI se
    /// déclenche à l'apparition de la vue : le panneau se figeait tout seul, dès son
    /// ouverture, et relâcher Cmd ne collait plus ni ne fermait plus. Signalé en usage réel
    /// le 2026-09-01, sous la forme « la fenêtre de maintien est bloquée ».
    ///
    /// Un survol n'est pas une intention, un MOUVEMENT en est une. Le moniteur ne vit que
    /// le temps de l'affichage, et il s'arrête dès que le gel est acquis.
    private func surveillerLeMouvement() {
        guard moniteurDeMouvement == nil else { return }
        moniteurDeMouvement = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { [weak self] _ in
            guard let self, overlay.estVisible, !machine.fige,
                  overlay.cadre.contains(NSEvent.mouseLocation) else { return }
            _ = traiter(.sourisEntree)
            arreterLaSurveillanceDuMouvement()
            surveillerLeClicExterieur()
        }
    }

    private func arreterLaSurveillanceDuMouvement() {
        if let moniteurDeMouvement {
            NSEvent.removeMonitor(moniteurDeMouvement)
        }
        moniteurDeMouvement = nil
    }

    /// Referme un overlay FIGÉ sur un clic ailleurs.
    ///
    /// Sans lui, un panneau figé dont l'utilisateur s'éloigne resterait à l'écran jusqu'à
    /// un Échap : `fige` ne se lève pas quand la souris ressort, et c'est voulu. Le moniteur
    /// ne vit que le temps du gel, et il est GLOBAL parce que le panneau n'est jamais clé.
    private func surveillerLeClicExterieur() {
        guard moniteurDeClic == nil else { return }
        moniteurDeClic = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown,
                                                                      .rightMouseDown])
        { [weak self] _ in
            // Par la machine, et non `fermerLePanneau()` direct : fermer l'affichage seul
            // laissait la machine ouverte et figée, et chaque raccourci Cmd était avalé
            // ensuite (panne du 2026-11-01). La sortie `.fermer` referme le panneau.
            _ = self?.traiter(.clicExterieur)
            // Filet : un clic ailleurs a toujours refermé l'affichage, même si la machine
            // n'était plus ouverte. Sans effet de plus quand `.fermer` vient de le faire.
            self?.fermerLePanneau()
        }
    }

    private func arreterLaSurveillanceDuClic() {
        if let moniteurDeClic {
            NSEvent.removeMonitor(moniteurDeClic)
        }
        moniteurDeClic = nil
    }

    /// Repose l'aperçu sur la ligne SÉLECTIONNÉE du panneau de recherche, à côté du
    /// panneau. Même rôle que `rafraichirLApercuDuGeste`, même panneau : le contenu
    /// affiché est la règle pure et testée `LigneDeMenu.apercu`, ce fichier ne fait que
    /// la brancher. Un index hors bornes, ou un panneau fermé, range l'aperçu au lieu de
    /// le laisser orphelin.
    private func rafraichirLApercuDeLaRecherche() {
        guard recherchePanel.estVisible,
              rechercheModel.lignes.indices.contains(rechercheModel.index),
              let entree = entreesDuPanneau[rechercheModel.lignes[rechercheModel.index].id]
        else {
            apercu.masquer()
            return
        }
        apercu.afficher(entree, pres: recherchePanel.cadre)
    }

    /// Repose l'aperçu sur la ligne SÉLECTIONNÉE du geste maintenu.
    ///
    /// Appelée après l'affichage de l'overlay et à chaque déplacement. Elle ne fait rien
    /// tant que l'overlay n'est pas visible : pendant les 150 ms d'attente, le geste peut
    /// encore se terminer en Cmd-V ordinaire, et un aperçu qui clignoterait là serait
    /// exactement ce que le report de l'affichage cherche à éviter.
    private func rafraichirLApercuDuGeste() {
        guard overlay.estVisible, model.index < model.items.count else { return }
        apercu.afficher(model.items[model.index], pres: overlay.cadre)
    }

    /// Fabrique après coup la vignette des images entrées avant la migration v2.
    ///
    /// Une migration ajoute une colonne, elle ne remplit pas le passé : sans ce rattrapage,
    /// tout l'historique déjà capturé resterait au symbole générique jusqu'à ce que chaque
    /// image soit recopiée une par une.
    ///
    /// Hors de la boucle principale, parce qu'il RELIT les charges utiles, ce qui est
    /// exactement ce que le reste du produit s'interdit de faire au premier plan. Fait une
    /// fois, borné par le nombre d'images en base.
    private func rattraperLesVignettes() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self,
                  let ids = journal.essayer("store", "liste des images sans vignette", {
                      try self.store.imagesSansVignette(limit: 500)
                  }) else { return }
            guard !ids.isEmpty else { return }
            var faites = 0
            for id in ids {
                guard let octets = journal.essayer("store", "lecture d'une image", { try self.store.payload(id) }) ?? nil,
                      let vignette = SystemPasteboard.vignette(octets) else { continue }
                if journal.essayer("store", "écriture d'une vignette", { try self.store.setThumb(id, vignette) }) != nil {
                    faites += 1
                }
            }
            journal.info("rattrapage", "\(faites) vignettes fabriquées sur \(ids.count) images")
        }
    }

    /// Lit le texte des images entrées sans OCR et le pose dans `searchText`.
    ///
    /// Clone exact de `rattraperLesVignettes()` : même file d'attente de fond, même
    /// bornage, même relecture de la charge utile. C'est le seul moment où l'OCR tourne,
    /// jamais dans la boucle de capture, qui doit rester rapide. On écrit
    /// `definirTexteRecherche` MÊME quand l'OCR ne rend rien, pour marquer `ocrFait = 1`
    /// et ne pas relire cette image à chaque lancement.
    private func rattraperLOCR() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self,
                  let ids = journal.essayer("store", "liste des images sans OCR", {
                      try self.store.imagesSansTexteOCR(limit: 500)
                  }) else { return }
            guard !ids.isEmpty else { return }
            let debut = Date()
            for id in ids {
                guard let octets = journal.essayer("store", "lecture d'une image", { try self.store.payload(id) }) ?? nil
                else { continue }
                let texte = SystemPasteboard.texteOCR(octets)
                journal.essayer("store", "écriture du texte OCR") { try self.store.definirTexteRecherche(id, texte ?? "") }
            }
            journal.info("rattrapage", "OCR de \(ids.count) images en \(millisecondesDepuis(debut)) ms")
        }
    }
}
