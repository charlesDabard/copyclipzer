import Darwin
import Foundation

/// Ce qu'une analyse a rendu.
///
/// `indisponible` n'est PAS un refus : le service de capture conserve la copie et
/// l'écrit au journal. Une panne du moteur ne doit pas transformer le presse-papiers
/// en boîte noire où plus rien n'entre, et une alerte silencieuse serait pire que
/// le défaut qu'on répare.
enum ResultatSecret: Equatable {
    case propre
    case trouve(regle: String)
    case indisponible(String)
}

/// Un moteur qui dit si un texte ressemble à un secret.
///
/// Le rappel est appelé sur le fil principal. Une implémentation de test peut le faire
/// SYNCHRONEMENT : c'est ce qui garde les tests de capture déterministes, sans boucle
/// d'exécution, alors que le vrai moteur travaille sur sa propre file.
protocol AnalyseurDeSecrets {
    func analyser(_ texte: String, terminer: @escaping (ResultatSecret) -> Void)
}

/// Où trouver le binaire gitleaks.
///
/// L'application en embarque un dans `Contents/Resources/gitleaks` ; c'est lui qui
/// fait foi, et sa version est inscrite dans le bundle au build. Le binaire du système
/// n'est qu'un repli pour un bundle incomplet et pour les tests locaux.
enum LocalisationGitleaks {
    static func binaireEmbarque(_ bundle: Bundle = .main) -> URL? {
        bundle.url(forResource: "gitleaks", withExtension: nil)
    }

    static func binaireDuSysteme() -> URL? {
        var chemins = [
            "/opt/homebrew/bin/gitleaks",
            "/usr/local/bin/gitleaks",
            "/usr/bin/gitleaks",
        ]
        if let path = ProcessInfo.processInfo.environment["PATH"] {
            chemins += path.split(separator: ":").map { "\($0)/gitleaks" }
        }
        return chemins.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            .map { URL(fileURLWithPath: $0) }
    }
}

/// Le moteur réel : gitleaks lancé sur l'entrée standard, rapport JSON sur la sortie
/// standard.
///
/// Le lancement et l'analyse vivent sur une file dédiée, jamais sur le fil principal :
/// mesuré à 20 ms sur une clé de 20 octets, mais à 380 ms sur 1,1 Mo de texte, ce qui
/// gèlerait le tap clavier au moment d'un collage. La file est SÉRIE : deux copies
/// rapprochées sont analysées dans l'ordre, et leurs insertions suivent le même ordre.
struct DetecteurGitleaks: AnalyseurDeSecrets {
    let binaire: URL?
    private let file: DispatchQueue

    init(binaire: URL?,
         file: DispatchQueue = DispatchQueue(label: "io.github.copyclipzer.secrets", qos: .utility))
    {
        self.binaire = binaire
        self.file = file
    }

    func analyser(_ texte: String, terminer: @escaping (ResultatSecret) -> Void) {
        guard !texte.isEmpty else {
            terminer(.propre)
            return
        }
        guard let binaire, FileManager.default.isExecutableFile(atPath: binaire.path) else {
            terminer(.indisponible("binaire gitleaks absent"))
            return
        }
        file.async {
            let resultat = Self.executer(binaire: binaire, texte: texte)
            DispatchQueue.main.async { terminer(resultat) }
        }
    }

    /// Lance gitleaks et attend son rapport. Synchrone à dessein : c'est la file de
    /// `analyser` qui l'appelle, et les tests locaux l'appellent directement.
    static func executer(binaire: URL, texte: String) -> ResultatSecret {
        let processus = Process()
        processus.executableURL = binaire
        processus.arguments = [
            "stdin", "--no-banner", "--redact",
            "--report-format", "json", "--report-path", "-",
        ]

        // Un `GITLEAKS_CONFIG` ou `GITLEAKS_CONFIG_TOML` hérité du shell changerait
        // silencieusement les règles. Le moteur embarqué applique SA configuration
        // compilée, et le dossier courant est écarté pour qu'un `.gitleaks.toml`
        // traînant dans le dossier de lancement ne s'invite pas non plus.
        var environnement = ProcessInfo.processInfo.environment
        environnement.removeValue(forKey: "GITLEAKS_CONFIG")
        environnement.removeValue(forKey: "GITLEAKS_CONFIG_TOML")
        processus.environment = environnement
        processus.currentDirectoryURL = FileManager.default.temporaryDirectory

        let entree = Pipe()
        let sortie = Pipe()
        processus.standardInput = entree
        processus.standardOutput = sortie
        // Les diagnostics de gitleaks partent sur stderr. Les lire en parallèle pour
        // éviter un tuyau plein compliquerait pour deux lignes de journal inutiles ;
        // le code de sortie suffit à nommer une panne.
        processus.standardError = FileHandle.nullDevice

        do {
            try processus.run()
        } catch {
            return .indisponible("lancement impossible : \(error.localizedDescription)")
        }

        // SIGPIPE tuerait l'application si gitleaks s'arrêtait avant d'avoir tout lu.
        // `F_SETNOSIGPIPE` limite la casse à une écriture qui lève, et cette écriture
        // est déjà sous `try?`.
        _ = fcntl(entree.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        let donnees = Data(texte.utf8)
        DispatchQueue.global(qos: .utility).async {
            try? entree.fileHandleForWriting.write(contentsOf: donnees)
            try? entree.fileHandleForWriting.close()
        }

        // Un gitleaks qui se bloque ne doit pas bloquer la file pour toujours. Cinq
        // secondes couvrent très largement un presse-papiers normal (380 ms pour 1,1 Mo).
        let chien = DispatchWorkItem {
            if processus.isRunning { processus.terminate() }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5, execute: chien)

        let brut = sortie.fileHandleForReading.readDataToEndOfFile()
        processus.waitUntilExit()
        chien.cancel()

        if processus.terminationReason == .uncaughtSignal {
            return .indisponible("analyse interrompue après 5 s")
        }
        return resultat(code: processus.terminationStatus,
                        sortie: String(decoding: brut, as: UTF8.self))
    }

    /// Traduit le rapport JSON. Fonction PURE, testée sans lancer de processus.
    ///
    /// Le code de sortie ne sert qu'à distinguer un rapport VIDE d'une panne : gitleaks
    /// rend 0 sans trouvaille et 1 avec, mais un tableau `[]` reste la source de vérité.
    static func resultat(code: Int32, sortie: String) -> ResultatSecret {
        if let donnees = sortie.data(using: .utf8),
           let objet = try? JSONSerialization.jsonObject(with: donnees),
           let trouvailles = objet as? [[String: Any]]
        {
            guard let premiere = trouvailles.first else { return .propre }
            return .trouve(regle: premiere["RuleID"] as? String ?? "inconnue")
        }
        if code == 0 { return .propre }
        if code == 1 { return .indisponible("rapport gitleaks illisible") }
        return .indisponible("gitleaks a rendu le code \(code)")
    }
}
