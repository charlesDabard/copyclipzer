import AppKit
import SwiftUI

/// L'état de la fenêtre du dictionnaire : la liste, l'entrée sélectionnée, et les
/// deux champs en cours d'édition. Les gestes (enregistrer, supprimer, nouveau) sont
/// des fermetures, comme partout dans le projet.
final class DictionnaireModel: ObservableObject {
    @Published var entrees: [DictionnaireEntree] = []
    @Published var selection: String? {
        didSet { chargerLaSelection() }
    }
    @Published var motCle = ""
    @Published var texte = ""
    @Published var erreur: String?
    @Published var demandeSuppression = false
    /// Incrémenté pour redonner le focus au champ du raccourci après un « nouveau ».
    @Published var focusDemande = 0

    var onEnregistrer: ((String?, String, String) -> Void)?
    var onSupprimer: ((String) -> Void)?
    var onNouveau: (() -> Void)?

    /// Vrai pendant qu'on remplace la liste : `selection` ne doit alors pas écraser
    /// les champs en cours d'édition.
    private var enChargement = false

    func remplacerLesEntrees(_ nouvelles: [DictionnaireEntree]) {
        enChargement = true
        entrees = nouvelles
        if let id = selection, !nouvelles.contains(where: { $0.id == id }) {
            selection = nil
        }
        enChargement = false
        chargerLaSelection()
    }

    func preparerNouveau(texte: String = "") {
        enChargement = true
        selection = nil
        enChargement = false
        motCle = motClePropose(pour: texte)
        self.texte = texte
        erreur = nil
        focusDemande += 1
    }

    func chargerLaSelection() {
        guard !enChargement,
              let id = selection,
              let entree = entrees.first(where: { $0.id == id }) else { return }
        motCle = entree.motCle
        texte = entree.texte
        erreur = nil
    }
}

/// La fenêtre de gestion du dictionnaire personnel. Glu AppKit non testée : la règle
/// du raccourci proposé et le format d'une entrée vivent dans les fichiers purs.
final class FenetreDictionnaire {
    private let store: Store
    private let model = DictionnaireModel()
    private var fenetre: NSWindow?

    init(store: Store) {
        self.store = store
        model.onEnregistrer = { [weak self] id, motCle, texte in
            self?.enregistrer(id: id, motCle: motCle, texte: texte)
        }
        model.onSupprimer = { [weak self] id in self?.supprimer(id) }
        model.onNouveau = { [weak self] in self?.model.preparerNouveau() }
    }

    /// Ouvre la fenêtre. `prefill` vient du bouton livre d'une ligne de l'historique :
    /// le texte copié arrive dans l'éditeur et le raccourci proposé dans son champ.
    func afficher(prefill: String? = nil) {
        recharger()
        if let prefill {
            model.preparerNouveau(texte: prefill)
        } else if model.selection == nil, let premier = model.entrees.first {
            model.selection = premier.id
        }
        let fenetre = self.fenetre ?? creerLaFenetre()
        self.fenetre = fenetre
        fenetre.center()
        NSApp.activate(ignoringOtherApps: true)
        fenetre.makeKeyAndOrderFront(nil)
        journal.info("dictionnaire", "fenêtre ouverte, \(model.entrees.count) entrée(s)")
    }

    private func creerLaFenetre() -> NSWindow {
        let hote = NSHostingController(rootView: DictionnaireView(model: model))
        let fenetre = NSWindow(contentViewController: hote)
        fenetre.title = l10n("dictionnaire.titre")
        fenetre.isReleasedWhenClosed = false
        fenetre.setContentSize(NSSize(width: 780, height: 500))
        return fenetre
    }

    private func recharger() {
        let entrees = journal.essayer("dictionnaire", "lecture des entrées") {
            try store.dictionnaireTout()
        } ?? []
        model.remplacerLesEntrees(entrees)
    }

    private func enregistrer(id: String?, motCle: String, texte: String) {
        let raccourci = motCle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raccourci.isEmpty,
              !texte.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            model.erreur = l10n("dictionnaire.champs_vides")
            return
        }
        let maintenant = Date().timeIntervalSince1970
        let existante = id.flatMap { identifiant in model.entrees.first { $0.id == identifiant } }
        let entree = DictionnaireEntree(id: id ?? UUID().uuidString,
                                        motCle: raccourci,
                                        texte: texte,
                                        createdAt: existante?.createdAt ?? maintenant,
                                        modifiedAt: maintenant)
        do {
            try store.enregistrerDictionnaire(entree)
            recharger()
            model.selection = entree.id
            model.erreur = nil
            journal.info("dictionnaire", "entrée enregistrée (\(raccourci.count) caractères de raccourci)")
        } catch {
            model.erreur = l10n("dictionnaire.erreur_enregistrement")
            journal.erreur("dictionnaire", "enregistrement : \(error)")
        }
    }

    private func supprimer(_ id: String) {
        journal.essayer("dictionnaire", "suppression d'une entrée") {
            try store.supprimerDictionnaire(id)
        }
        model.selection = nil
        model.preparerNouveau()
        recharger()
    }
}

struct DictionnaireView: View {
    @ObservedObject var model: DictionnaireModel
    @FocusState private var champRaccourciFocalise: Bool

    var body: some View {
        HStack(spacing: 0) {
            liste
            Divider()
            formulaire
        }
        .frame(minWidth: 720, minHeight: 460)
        .onAppear {
            if model.selection == nil { champRaccourciFocalise = true }
        }
        .onChange(of: model.focusDemande) { _ in
            champRaccourciFocalise = true
        }
        .confirmationDialog(l10n("dictionnaire.supprimer_confirmation.titre"),
                            isPresented: $model.demandeSuppression,
                            titleVisibility: .visible)
        {
            Button(l10n("dictionnaire.supprimer"), role: .destructive) {
                if let id = model.selection { model.onSupprimer?(id) }
            }
            Button(l10n("commun.annuler"), role: .cancel) {}
        } message: {
            Text(l10n("dictionnaire.supprimer_confirmation.info"))
        }
    }

    private var liste: some View {
        VStack(spacing: 0) {
            List(selection: $model.selection) {
                ForEach(model.entrees) { entree in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entree.motCle)
                            .font(.system(size: 13, weight: .medium))
                        Text(entree.texte)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .padding(.vertical, 2)
                    .tag(entree.id)
                }
            }
            .listStyle(.sidebar)
            Divider()
            HStack {
                Button {
                    model.onNouveau?()
                } label: {
                    Image(systemName: "plus")
                }
                .buttonStyle(.borderless)
                .help(l10n("dictionnaire.nouveau"))
                Spacer()
                Text("\(model.entrees.count)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .padding(8)
        }
        .frame(width: 280)
    }

    private var formulaire: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(l10n("dictionnaire.explication"))
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Text(l10n("dictionnaire.mot_cle"))
                .font(.system(size: 12, weight: .semibold))
            TextField(l10n("dictionnaire.mot_cle.exemple"), text: $model.motCle)
                .textFieldStyle(.roundedBorder)
                .focused($champRaccourciFocalise)
            Text(l10n("dictionnaire.texte"))
                .font(.system(size: 12, weight: .semibold))
            TextEditor(text: $model.texte)
                .font(.system(size: 13))
                .frame(minHeight: 220)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.12)))
            if let erreur = model.erreur {
                Text(erreur)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
            }
            Spacer(minLength: 0)
            HStack {
                Button(l10n("dictionnaire.supprimer")) {
                    model.demandeSuppression = true
                }
                .disabled(model.selection == nil)
                Spacer()
                Button(l10n("dictionnaire.enregistrer")) {
                    model.onEnregistrer?(model.selection, model.motCle, model.texte)
                }
                .keyboardShortcut("s", modifiers: .command)
            }
        }
        .padding(16)
    }
}
