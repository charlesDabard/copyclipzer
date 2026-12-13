import CryptoKit
import Foundation

/// Capture hybride. macOS ne fournit aucune notification de changement du
/// presse-papiers, donc tout le corpus interroge `changeCount` en boucle et
/// arbitre entre latence et CPU. Copyclipzer échappe à cet arbitrage parce que le
/// tap clavier exigé par le geste Cmd voit aussi passer Cmd-C : `captureNow()`
/// est appelée immédiatement à la copie, et le timer lent ne sert plus que de
/// filet pour le menu Édition, le glisser-déposer, les Services et `pbcopy`.
final class CaptureService {
    private let pasteboard: PasteboardReading
    private let store: Store
    private var policy: CapturePolicy
    private let deviceID: String
    /// Le moteur de secrets, nil quand l'application n'en a pas (uniquement les tests
    /// qui ne testent pas ce chemin). Le filtre ne s'active que si l'interrupteur est
    /// ouvert ET que ce moteur existe.
    private let detecteur: AnalyseurDeSecrets?
    /// L'interrupteur « ne pas enregistrer les secrets ». Vrai par défaut côté
    /// `Reglages` ; ce service ne fait que recevoir la valeur courante.
    private var filtreSecretsActif: Bool
    /// Une indisponibilité ne s'écrit qu'une fois par panne : sinon un gitleaks
    /// introuvable remplirait le journal à chaque copie. Remis à zéro dès qu'une
    /// analyse rend autre chose.
    private var indisponibiliteSignalee = false
    private var lastCount: Int
    private var timer: Timer?

    /// Une relance est due au tour suivant : la dernière lecture a rendu `nil` ou un
    /// contenu VIDE, ce qui arrive quand l'écriture est encore en cours, types
    /// déclarés mais type promis pas encore matérialisé. Mesuré le 2026-09-30 :
    /// quatre dictées SuperWhisper ont été lues 40 ms après leur écriture et n'ont
    /// rien laissé en base alors que le texte tenait encore une seconde. Le
    /// remplissage d'un type promis ne fait pas bouger `changeCount` : sans relance,
    /// le compteur est consommé pour rien et le texte est perdu. Une seule relance,
    /// jamais deux, sinon un contenu réellement vide se relirait à chaque tour.
    private var relance = false

    /// Appelé après l'enregistrement d'une NOUVELLE image, avec son id et ses octets.
    /// Sert à lancer l'OCR en tâche de fond depuis la couche applicative : ce fichier est
    /// pur et symlinké dans les tests, il ne connaît ni Vision ni AppKit. Sans ce signal,
    /// l'OCR ne tournait qu'au rattrapage du démarrage, jamais sur une image copiée à chaud.
    var onImageCapturee: ((String, Data) -> Void)?

    init(pasteboard: PasteboardReading, store: Store, policy: CapturePolicy,
         deviceID: String, detecteur: AnalyseurDeSecrets? = nil,
         filtreSecretsActif: Bool = false)
    {
        self.pasteboard = pasteboard
        self.store = store
        self.policy = policy
        self.deviceID = deviceID
        self.detecteur = detecteur
        self.filtreSecretsActif = filtreSecretsActif
        lastCount = pasteboard.changeCount
    }

    /// Rend `true` si une nouvelle entrée a été enregistrée.
    @discardableResult
    func poll() -> Bool {
        let count = pasteboard.changeCount
        let dueAUneRelance = relance
        relance = false
        if !dueAUneRelance, count == lastCount {
            return false
        }
        lastCount = count

        guard let snapshot = pasteboard.read() else {
            if !dueAUneRelance {
                relance = true
            }
            return false
        }
        let decision = policy.decide(snapshot)
        let source = snapshot.sourceBundleID ?? "app inconnue"
        guard case let .keep(kind) = decision else {
            // Le vide seul se relit. Un marqueur, une application exclue ou un contenu
            // refusé sont des refus définitifs : les relire ne changerait rien.
            if case .ignore("vide") = decision, !dueAUneRelance {
                relance = true
            }
            // Le motif part au journal, jamais le contenu. Le vide relu une seconde fois
            // y figure aussi : c'est la trace d'une copie PERDUE (incident SuperWhisper).
            if case let .ignore(motif) = decision, motif != "vide" || dueAUneRelance {
                // Un refus « vide » ne dit pas POURQUOI le presse-papiers était vide.
                // Les types DÉCLARÉS le disent, et ils ne portent aucun contenu : mesuré
                // le 2026-10-21, une mention Slack copiée depuis Firefox n'offrait que
                // `public.html` et un `public.utf8-plain-text` de zéro octet. Sans cette
                // liste, il fallait relire le presse-papiers à la main pour le savoir.
                let types = motif == "vide"
                    ? ", types [\(snapshot.types.joined(separator: ", "))]"
                    : ""
                journal.info("capture", "copie ignorée (\(motif)\(types)) depuis \(source)")
            }
            return false
        }

        let texteASoumettre = texteDesSecrets(snapshot)
        // Au-delà du plafond de blob, l'entrée sera refusée de toute façon : lancer
        // gitleaks dessus ne ferait que retarder un refus déjà acquis.
        let sousLePlafond = texteASoumettre.utf8.count <= BlobStore.plafond
        guard filtreSecretsActif, let detecteur, !texteASoumettre.isEmpty, sousLePlafond else {
            return enregistrer(snapshot: snapshot, kind: kind, source: source, issue: .propre)
        }

        // Le moteur réel répond sur le fil principal, après son passage sur sa file
        // dédiée. La valeur rendue ici ne vaut donc que pour un moteur SYNCHRONE (les
        // tests) ; l'application n'utilise pas le retour, seuls le journal et la base
        // comptent.
        var resultat = false
        detecteur.analyser(texteASoumettre) { [weak self] issue in
            resultat = self?.enregistrer(snapshot: snapshot, kind: kind, source: source,
                                         issue: issue) ?? false
        }
        return resultat
    }

    /// Tout ce qui peut être écrit dans l'entrée, pas seulement le type retenu : une
    /// image accompagnée d'un texte écrit ce texte dans `searchText`, et le laisser
    /// passer ferait entrer un secret par la petite porte. Le RTF n'est décodé que si
    /// le texte brut manque ; les fichiers n'exposent que leurs chemins.
    private func texteDesSecrets(_ s: RawSnapshot) -> String {
        var morceaux: [String] = []
        if let texte = s.text, !texte.isEmpty { morceaux.append(texte) }
        if let rtf = s.rtf, let texte = String(data: rtf, encoding: .utf8),
           !texte.isEmpty, texte != s.text
        {
            morceaux.append(texte)
        }
        if !s.fileURLs.isEmpty { morceaux.append(s.fileURLs.joined(separator: "\n")) }
        return morceaux.joined(separator: "\n")
    }

    private func enregistrer(snapshot: RawSnapshot, kind: ClipKind, source: String,
                             issue: ResultatSecret) -> Bool
    {
        switch issue {
        case let .trouve(regle):
            // La règle part au journal, jamais le contenu : elle suffit à comprendre
            // le refus sans écrire la clé quelque part.
            indisponibiliteSignalee = false
            journal.info("capture", "copie ignorée (secret \(regle)) depuis \(source)")
            return false
        case let .indisponible(motif):
            if !indisponibiliteSignalee {
                indisponibiliteSignalee = true
                journal.alerte("secrets", "filtre indisponible (\(motif)), copies conservées")
            }
        case .propre:
            indisponibiliteSignalee = false
        }

        let payload = chargeUtile(kind: kind, snapshot: snapshot)
        let texte = snapshot.fileURLs.isEmpty
            ? (snapshot.text ?? "")
            : snapshot.fileURLs.joined(separator: "\n")
        let brut = payload ?? Data(texte.utf8)
        guard brut.count <= BlobStore.plafond else {
            journal.alerte("capture", "copie \(kind.rawValue) de \(brut.count) octets IGNORÉE, au-delà du "
                + "plafond de \(BlobStore.plafond) octets, depuis \(source)")
            return false
        }

        let hash = SHA256.hash(data: brut).map { String(format: "%02x", $0) }.joined()
        let now = Date().timeIntervalSince1970
        let item = ClipItem(
            id: UUID().uuidString, createdAt: now, modifiedAt: now, deviceID: deviceID,
            kind: kind, title: String(texte.prefix(200)), searchText: texte,
            contentHash: hash, byteSize: brut.count,
            sourceBundleID: snapshot.sourceBundleID, pinned: false,
            isRemote: snapshot.types.contains("com.apple.is-remote-clipboard"),
            // Transportée, jamais fabriquée ici : ce fichier est PUR et symlinké dans
            // la cible de test, et une vignette a besoin d'AppKit. Elle vient de
            // `SystemPasteboard`, le seul fichier de ce dossier qui l'importe déjà.
            thumb: snapshot.vignette
        )

        let cree = journal.essayer("capture", "enregistrement d'une copie \(kind.rawValue)") {
            try store.insert(item, payload: payload, uti: snapshot.types.first ?? "public.utf8-plain-text")
        }
        switch cree {
        case true?:
            journal.info("capture", "nouvelle entrée \(kind.rawValue), \(brut.count) octets, depuis \(source)")
        case false?:
            journal.info("capture", "doublon \(kind.rawValue) remonté en tête, depuis \(source)")
        case nil:
            break
        }
        if cree == true, item.kind == .image, let octets = snapshot.image {
            onImageCapturee?(item.id, octets)
        }
        return cree ?? false
    }

    /// Ce qui part dans `payload`, selon le type RETENU, et rien d'autre.
    ///
    /// Correction du 2026-10-17. La charge utile était `image ?? rtf` quel que soit le type
    /// retenu, or le Finder dépose l'ICÔNE du fichier en TIFF à côté de son URL. Une copie
    /// de fichier stockait donc 4 Mo d'icône (mesuré dans la base réelle) et, pire, son
    /// empreinte était celle de l'icône : deux fichiers de même icône, deux PDF ou deux
    /// dossiers, se confondaient en une seule entrée, le second effaçant le premier. Pour
    /// les fichiers, l'empreinte porte désormais sur les chemins, comme pour le texte.
    private func chargeUtile(kind: ClipKind, snapshot: RawSnapshot) -> Data? {
        switch kind {
        case .image: return snapshot.image
        case .rtf: return snapshot.rtf
        case .text, .files: return nil
        }
    }

    /// Déclare qu'un `changeCount` vient de NOUS et ne doit pas être capturé.
    ///
    /// Appelée par `Paster` juste après son écriture. Sans elle, notre propre collage
    /// revient en base : en collage texte brut nous n'écrivons que `searchText` en
    /// `.string`, `poll()` le lit, `CapturePolicy.decide` rend `.keep(.text)`, le hash
    /// diffère de celui de l'entrée RTF ou image d'origine, et `Store.insert` crée une
    /// NOUVELLE ligne. Coller une entrée RTF en texte brut polluait l'historique d'un
    /// doublon texte, à chaque fois. La restauration désactivée par défaut n'y change
    /// rien : c'est notre ÉCRITURE que la capture voit, pas la restauration.
    ///
    /// Seul le compteur exact est sauté. Un compteur ultérieur, donc une vraie copie
    /// de l'utilisateur, entre normalement.
    func ignorerJusqua(_ changeCount: Int) {
        lastCount = changeCount
    }

    /// Appelée par le tap clavier dès qu'un Cmd-C ou un Cmd-X passe. Un court
    /// délai laisse l'application source finir d'écrire dans le presse-papiers.
    func captureNow() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.poll() }
    }

    /// 0,5 s et non 1,0 : SuperWhisper n'expose chaque dictée qu'une seconde dans le
    /// presse-papiers avant de restaurer le contenu précédent (mesuré le 2026-09-28),
    /// et un filet de même période pouvait tomber juste avant l'écriture puis juste
    /// après la restauration. À 0,5 s, la fenêtre d'une seconde contient deux ticks.
    func start(interval: TimeInterval = 0.5) {
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.poll()
        }
    }

    /// Remplace à chaud la liste des bundles exclus de la capture. Les Réglages
    /// l'appellent quand l'utilisateur modifie la liste, sans relancer l'application.
    func definirBundlesExclus(_ ids: Set<String>) {
        policy = CapturePolicy(blockedBundleIDs: ids)
    }

    /// Ouvre ou ferme le filtre de secrets à chaud. Le moteur est déjà en place ; seul
    /// l'interrupteur change, ce qui évite de recréer un binaire ou une file.
    func definirFiltreSecrets(_ actif: Bool) {
        filtreSecretsActif = actif
    }

    func stop() {
        timer?.invalidate(); timer = nil
    }
}
