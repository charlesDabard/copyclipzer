import ApplicationServices
import CoreGraphics
import Foundation

/// Adaptateur entre CoreGraphics et la machine à états. Il ne décide rien : il
/// traduit des CGEvent en `HotKeyInput`, et avale l'événement quand la machine
/// le demande.
final class EventTap {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private let onInput: (HotKeyInput) -> Bool
    private let onCopyShortcut: () -> Void
    /// Appelé quand la frappe correspond au raccourci global configuré. L'événement est
    /// alors CONSOMMÉ par le tap, donc il n'atteint ni l'application de devant ni la
    /// logique du geste. Optionnel, comme le sont les autres gestes secondaires.
    private let onRaccourciGlobal: (() -> Void)?
    /// Appelé au relâchement d'un accord fn+Maj propre (voir `AccordFnMaj`). Rien n'est
    /// avalé : un `flagsChanged` ne se consomme jamais, il laisserait le modificateur
    /// coincé pour l'application de devant.
    private let onAccordFnMaj: (() -> Void)?
    /// Appelé pour chaque frappe ORDINAIRE (hors synthétique), avant l'aiguillage du
    /// geste. Rend `true` pour avaler l'événement : seul Tab est concerné, et seulement
    /// quand la barre de frappe propose quelque chose. Voir
    /// `BarreDeFrappeControleur.touche`.
    private let onFrappe: ((ToucheFrappee, CGEvent) -> Bool)?
    /// L'accord en cours. Un état, comme `etatPhysique`, parce qu'il se lit dans la SUITE
    /// des événements ; la règle, elle, vit dans `AccordFnMaj`, du côté pur.
    private var accordFnMaj = AccordFnMaj()
    /// L'état VIVANT du geste, relu à chaque événement. Une fermeture et non une
    /// copie : le tap ne détient aucun état, il va le lire là où il vit, dans la
    /// machine de l'assemblage. Un miroir tenu ici dériverait au premier oubli.
    private let etatDuGeste: () -> HotKeyState
    /// Le raccourci VIVANT, relu à chaque événement pour la même raison que
    /// `etatDuGeste` : changer le réglage doit prendre effet sans relancer le tap. nil quand
    /// aucune combinaison n'est active (fn+Maj choisi, choix pas encore fait, ou fenêtre
    /// de choix ouverte) : la frappe suit alors son chemin ordinaire.
    private let raccourciGlobal: () -> RaccourciGlobal?

    /// La frappe en cours de traitement, posée le temps de l'appel à `onInput` et à lui
    /// seul. C'est par elle que l'assemblage REJOUE un raccourci Cmd enchaîné sur un
    /// Cmd-V (`.collerNatifPuisRejouer`) : la frappe est avalée ici, puis reposée après
    /// le Cmd-V, pour que l'application reçoive les deux dans l'ordre où ils ont été
    /// tapés. Hors de cet appel, elle vaut nil : rien ne peut rejouer une frappe périmée.
    private(set) var evenementEnCours: CGEvent?

    /// Compteur des désactivations par le système depuis le lancement, pour le journal :
    /// une désactivation isolée est normale, une rafale dit que le fil principal rame.
    private var desactivations = 0
    /// Refus de création consécutifs, pour espacer leur trace. Voir `start()`.
    private var echecsDeDemarrage = 0

    /// Les drapeaux bruts du dernier `flagsChanged` du CLAVIER : ce que les doigts tiennent.
    /// Lu dans l'ordre des événements, jamais dans `CGEventSource.flagsState`, qui retarde
    /// sur le relâchement (mesuré : 3 ms après, il disait encore Cmd tenu).
    private var etatPhysique: UInt64 = 0
    /// Les appuis de modificateur posés par un processus sans le clavier, pas encore relâchés.
    private var appuisEnAttente: [Int64: UInt64] = [:]

    init(onInput: @escaping (HotKeyInput) -> Bool, onCopyShortcut: @escaping () -> Void,
         onRaccourciGlobal: (() -> Void)?,
         onAccordFnMaj: (() -> Void)? = nil,
         etatDuGeste: @escaping () -> HotKeyState,
         raccourciGlobal: @escaping () -> RaccourciGlobal?,
         onFrappe: ((ToucheFrappee, CGEvent) -> Bool)? = nil)
    {
        self.onInput = onInput
        self.onCopyShortcut = onCopyShortcut
        self.onRaccourciGlobal = onRaccourciGlobal
        self.onAccordFnMaj = onAccordFnMaj
        self.etatDuGeste = etatDuGeste
        self.raccourciGlobal = raccourciGlobal
        self.onFrappe = onFrappe
    }

    /// Idempotent. Sans la garde, un second appel écrase `tap` et `source` sans
    /// retirer les premiers : deux taps actifs, chaque frappe traversée deux fois
    /// (une flèche bas descend de deux rangs, V ouvre l'overlay puis déplace
    /// aussitôt la sélection), et le premier tap n'est plus référencé donc plus
    /// jamais arrêtable. Le cas n'a rien de théorique : `Permissions.surveiller`
    /// rappelle IMMÉDIATEMENT son callback quand l'autorisation est déjà accordée,
    /// donc `start()` puis `surveiller { start() }` suffit à le produire.
    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }

        let masque = (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.flagsChanged.rawValue)

        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let moi = Unmanaged<EventTap>.fromOpaque(refcon).takeUnretainedValue()
            return moi.traiter(type: type, event: event)
        }

        tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                options: .defaultTap, eventsOfInterest: CGEventMask(masque),
                                callback: callback,
                                userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else {
            // LE cas « le geste Cmd ne marche pas du tout ». Il passait sans un mot : le
            // retour était jeté par `_ = tap.start()`. L'accessibilité peut être cochée
            // dans les Réglages et pourtant refusée ici, quand l'exigence de signature ne
            // correspond plus au binaire (voir docs/CERTIFICAT-LOCAL.md).
            // Tracé au premier refus puis une fois sur douze : l'assemblage retente toutes
            // les cinq secondes, une ligne par minute suffit à dire que ça dure.
            echecsDeDemarrage += 1
            if echecsDeDemarrage % 12 == 1 {
                journal.erreur("tap", "création du tap clavier REFUSÉE par le système "
                    + "(accessibilité accordée = \(AXIsProcessTrusted() ? "oui" : "non"), "
                    + "essai \(echecsDeDemarrage)) : le geste Cmd, ⌥⌘V et la capture "
                    + "instantanée de Cmd-C sont inactifs")
            }
            return false
        }
        source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        // `GetMain` et non `GetCurrent` : un `start()` appelé depuis une queue de
        // fond ajouterait la source à une boucle qui ne tourne jamais. Le tap est
        // alors créé, activé, `start()` rend `true`, aucun événement n'arrive et
        // aucune erreur n'est signalée nulle part. Échec strictement silencieux.
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        etatPhysique = CGEventSource.flagsState(.hidSystemState).rawValue
        CGEvent.tapEnable(tap: tap, enable: true)
        journal.info("tap", "tap clavier démarré")
        return true
    }

    /// L'ordre des quatre gestes n'est pas décoratif : désactiver, retirer de la
    /// boucle, INVALIDER le port, puis relâcher.
    ///
    /// `CFRunLoopGetMain` et non `GetCurrent` : `deinit` s'exécute sur le thread
    /// qui relâche la dernière référence, et ce thread n'est pas choisi (une
    /// fermeture capturant le tap et libérée sur une queue globale suffit).
    /// Retirer la source d'une boucle qui ne la contient pas ne retire rien, et
    /// la boucle principale garderait la source et le port Mach vivants avec un
    /// refcon qui pointe sur un objet libéré.
    ///
    /// `CFMachPortInvalidate` : sans lui, chaque cycle arrêt puis relance (la
    /// tâche 12 en fera un autour de chaque collage synthétique) laisse en l'air
    /// un port et sa source, et c'est précisément l'objet qui porte encore le
    /// pointeur brut vers `self`. C'est ce geste qui ferme la fenêtre d'usage
    /// après libération que le `deinit` ne fait que réduire.
    func stop() {
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        if let tap {
            CFMachPortInvalidate(tap)
        }
        tap = nil; source = nil
    }

    /// Filet de sécurité contre un usage après libération. `userInfo` reçoit un
    /// `passUnretained(self)` : CoreGraphics ne retient PAS l'instance, alors que
    /// la boucle d'exécution, elle, retient la source et le port. Sans ce `deinit`,
    /// un `EventTap` relâché pendant que son tap tourne laisserait le callback
    /// déréférencer un pointeur mort à la frappe suivante. Le propriétaire doit
    /// malgré tout garder une référence forte pour toute la durée de vie de
    /// l'application : ce `deinit` limite les dégâts, il ne dispense de rien.
    deinit {
        stop()
    }

    private func traiter(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // Le système désactive un tap qui répond trop lentement. Sans ce
        // rattrapage, les raccourcis cessent SILENCIEUSEMENT de marcher au bout
        // de quelques jours : c'est le piège classique de CGEventTap.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            desactivations += 1
            // Les frappes de la fenêtre de coupure sont passées sans nous : si le
            // relâchement de Cmd y est tombé, le chien de garde de l'assemblage le
            // rattrapera (voir `relachementManque`). Le journal dit pourquoi le geste a pu
            // sembler bloqué juste avant.
            let cause = type == .tapDisabledByTimeout
                ? "délai dépassé (le fil principal a tardé à répondre)"
                : "intervention de l'utilisateur ou saisie sécurisée"
            journal.alerte("tap", "tap désactivé par le système, \(cause), réactivé "
                + "(\(desactivations) depuis le lancement)")
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags
        let code = event.getIntegerValueField(.keyboardEventKeycode)

        // Le suivi des modificateurs, pour le journal seulement : il ne change rien à
        // l'événement. Voir `appuisSansLeClavier`.
        if type == .flagsChanged {
            surveillerLesModificateurs(event, drapeaux: flags.rawValue)
        }
        // Le caractère que la disposition ACTIVE produit pour cette touche, Cmd ignoré :
        // « z » pour la touche marquée Z d'un clavier AZERTY, dont le code est celui du W
        // en QWERTY. Lu seulement sur une frappe, `flagsChanged` n'en porte pas. La
        // traduction elle-même reste dans `decider`, du côté pur.
        let caractere = type == .keyDown ? EventTap.caractere(de: event) : nil
        let estRepetition = type == .keyDown
            && event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        // Le tri « cet événement n'est pas de la main de l'utilisateur » vit dans
        // `Paster.estSynthetique`, qui lit les champs du `CGEvent` et appelle le
        // prédicat pur de `PastePolicy.swift`. Il ne s'arrête plus à notre signature :
        // le Cmd-V automatique d'une autre application doit être relayé lui aussi,
        // sinon il peut ouvrir le geste et se faire avaler (incident SuperWhisper du
        // 2026-09-30, mesuré au journal). Le filtre n'est PAS un `return` anticipé
        // posé ici : ce serait mettre la règle dans le seul fichier du projet que les
        // tests ne peuvent pas atteindre. Le tap lit les champs, `decider` décide, et
        // il le fait avant toute autre branche.

        // Tout l'aiguillage vit dans `decider`, du côté pur de `HotKeyMachine.swift`.
        // Ce fichier importe CoreGraphics et ne peut pas être symlinké dans la
        // cible de test : ce qui reste ici est donc, par construction, ce qui n'est
        // pas mesurable. On y laisse le strict minimum, la lecture des champs et
        // l'exécution de la décision, et jamais une règle.
        let typePur = EventTap.typePur(type)

        // Le raccourci global, AVANT l'aiguillage du geste et avant toute autre branche :
        // c'est la détection PRIORITAIRE demandée. La comparaison est exacte sur la touche
        // et les quatre modificateurs, donc ⌥⌘V ne peut pas être confondu avec le Cmd-V du
        // geste (qui n'a pas d'Option). Quand il correspond, l'événement est CONSOMMÉ : le
        // tap rend `nil`, ce qui empêche à la fois la frappe d'atteindre l'application de
        // devant et la machine à états de la voir. Quand il ne correspond pas, on ne fait
        // RIEN ici et le chemin existant du geste reste strictement inchangé.
        if typePur == .keyDown, let raccourci = raccourciGlobal(),
           correspondAuRaccourci(keycode: Int(code),
                                 option: flags.contains(.maskAlternate),
                                 commande: flags.contains(.maskCommand),
                                 majuscule: flags.contains(.maskShift),
                                 controle: flags.contains(.maskControl),
                                 raccourci: raccourci)
        {
            journal.info("raccourci", "raccourci global d'ouverture du panneau")
            onRaccourciGlobal?()
            return nil
        }

        let synthetique = Paster.estSynthetique(event, type: typePur)
        // Le Cmd-V posé par une AUTRE application (SuperWhisper, un lanceur, un outil de
        // dictée) : relayé brut, jamais soumis au geste. Tracé parce que c'est la cause de
        // l'incident du 2026-09-30, et que sans trace un collage qui « ne vient pas de
        // l'utilisateur » ne se distingue pas d'un bug de Copyclipzer. Le nôtre porte la
        // signature et n'est pas tracé ici, `Paster` le trace à la pose.
        if synthetique, typePur == .keyDown, code == 9, flags.contains(.maskCommand),
           event.getIntegerValueField(.eventSourceUserData) != signatureDuCollage
        {
            journal.info("tap", "Cmd-V synthétique d'un autre processus relayé tel quel "
                + "(pid \(event.getIntegerValueField(.eventSourceUnixProcessID)))")
        }

        // L'accord fn+Maj, nourri par le CLAVIER seul : un outil qui poste des
        // modificateurs (une macro, une dictée) n'ouvre pas le panneau. Il ne change rien
        // à l'événement, l'aiguillage du geste qui suit le voit à l'identique.
        if !synthetique {
            if typePur == .flagsChanged {
                if accordFnMaj.modificateurs(fn: flags.contains(.maskSecondaryFn),
                                             maj: flags.contains(.maskShift),
                                             autres: flags.contains(.maskCommand)
                                                 || flags.contains(.maskAlternate)
                                                 || flags.contains(.maskControl))
                {
                    onAccordFnMaj?()
                }
            } else if typePur == .keyDown {
                accordFnMaj.frappe()
            }
        }

        // La barre de frappe voit les frappes ordinaires, jamais les synthétiques.
        // Elle ne peut avaler qu'une touche, Tab, et seulement quand elle propose
        // quelque chose : tout le reste retombe dans l'aiguillage du geste ci-dessous.
        if !synthetique, typePur == .keyDown, let onFrappe,
           onFrappe(classerFrappe(code: code, caractere: caractere), event)
        {
            return nil
        }

        let decision = decider(type: typePur,
                               commandEnfonce: flags.contains(.maskCommand),
                               majEnfonce: flags.contains(.maskShift),
                               optionEnfonce: flags.contains(.maskAlternate),
                               controlEnfonce: flags.contains(.maskControl),
                               estSynthetique: synthetique,
                               code: code,
                               etat: etatDuGeste(),
                               caractere: caractere,
                               estRepetition: estRepetition)
        switch decision {
        case .relayer:
            return Unmanaged.passUnretained(event)

        case let .relayerApres(entree):
            _ = onInput(entree)
            return Unmanaged.passUnretained(event) // jamais avaler un modificateur

        case .capturerPuisRelayer:
            onCopyShortcut()
            return Unmanaged.passUnretained(event)

        case let .soumettre(entree):
            evenementEnCours = event
            defer { evenementEnCours = nil }
            return onInput(entree) ? nil : Unmanaged.passUnretained(event)
        }
    }

    /// Retient ce que le clavier tient, et journalise tout appui de modificateur qu'un
    /// processus pose sans lui et ne relâche pas dans la demi-seconde. Ne modifie jamais
    /// l'événement. Un outil qui appuie puis relâche aussitôt (une macro) est normal et ne
    /// laisse rien ; l'appui jamais relâché est la panne du 2026-10-18.
    private func surveillerLesModificateurs(_ event: CGEvent, drapeaux: UInt64) {
        let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
        let notre = event.getIntegerValueField(.eventSourceUserData) == signatureDuCollage
        guard pid != 0 || notre else {
            // Le clavier a parlé : l'état est de nouveau le sien, plus rien n'est en attente.
            etatPhysique = drapeaux
            appuisEnAttente.removeAll()
            return
        }
        let appuis = appuisSansLeClavier(drapeaux: drapeaux, etatPhysique: etatPhysique)
        guard appuis != 0 else {
            appuisEnAttente[pid] = nil // relâché par son posteur
            return
        }
        appuisEnAttente[pid] = appuis
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, let restants = appuisEnAttente[pid], restants != 0 else { return }
            appuisEnAttente[pid] = nil
            journal.alerte("clavier", "\(notre ? "COPYCLIPZER" : "le processus \(pid)") a laissé un "
                + "appui \(nomsDesModificateurs(restants)) que le clavier ne tient pas : les "
                + "applications peuvent croire la touche enfoncée (Entrée lue comme Cmd-Entrée) "
                + "jusqu'au prochain appui réel sur ce modificateur")
        }
    }

    /// Le texte que la disposition active produit pour cette frappe, sans les
    /// modificateurs, ou nil. `keyboardGetUnicodeString` et non `NSEvent` : ce fichier
    /// n'importe pas AppKit. Mesuré le 2026-10-17 sur la disposition française avec Cmd
    /// enfoncé : code 6 rend « w », code 13 rend « z », code 18 rend « & ».
    private static func caractere(de event: CGEvent) -> String? {
        var longueur = 0
        var tampon = [UniChar](repeating: 0, count: 4)
        event.keyboardGetUnicodeString(maxStringLength: tampon.count, actualStringLength: &longueur,
                                       unicodeString: &tampon)
        guard longueur > 0 else { return nil }
        return String(utf16CodeUnits: tampon, count: min(longueur, tampon.count))
    }

    /// La seule traduction que le tap garde pour lui. Les types de désactivation
    /// sont interceptés plus haut, et le masque ne demande que `keyDown` et
    /// `flagsChanged` : `.autre` n'est donc atteint que par surprise, et se relaie.
    private static func typePur(_ type: CGEventType) -> HotKeyEventType {
        switch type {
        case .keyDown: return .keyDown
        case .flagsChanged: return .flagsChanged
        default: return .autre
        }
    }
}
