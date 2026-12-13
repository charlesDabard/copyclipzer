import AppKit
import SwiftUI

/// L'état de la barre : le mot en cours et ce qu'il propose. Les événements sont des
/// fermetures et non des `@Published`, comme les autres modèles du projet : un clic
/// est un geste, le publier redessinerait la barre pour rien.
final class BarreDeFrappeModel: ObservableObject {
    @Published var mot: String = ""
    @Published var suggestions: [SuggestionFrappe] = []
    var onChoisir: ((SuggestionFrappe) -> Void)?
}

/// Le panneau ne prend JAMAIS le focus : la frappe continue dans le champ de
/// l'application de devant, et un clic sur une suggestion ne doit pas la faire passer
/// derrière. `canBecomeKey` à `false` et `.nonactivatingPanel` sont les deux moitiés
/// de cette garantie, la même que celle de l'overlay du geste Cmd.
private final class PanneauDeBarre: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Le premier clic doit atteindre la suggestion. Une fenêtre non clé ne l'envoie pas
/// à ses vues par défaut, et sans cette redéfinition il faudrait cliquer deux fois :
/// la première pour « activer » un panneau qui ne s'active justement jamais.
private final class HoteDeBarre: NSHostingView<BarreDeFrappeView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// La barre de suggestions qui paraît sous la barre des menus pendant la frappe.
///
/// Elle ne lit ni n'écrit jamais le presse-papiers elle-même : elle montre, et rend
/// la suggestion cliquée à l'assemblage, qui décide de l'insertion.
final class BarreDeFrappePanel {
    /// Largeur de la barre VISIBLE, hors marge d'ombre. Fixe : une barre qui change
    /// de largeur à chaque suggestion sauterait horizontalement sous les yeux, et une
    /// barre centrée qui danse est plus gênante qu'une barre un peu large.
    private static let largeur: CGFloat = 640
    private static let hauteur: CGFloat = 44
    /// Marge autour de la barre visible, pour que l'ombre SwiftUI ait de la place.
    private static let marge: CGFloat = 14

    private let panel: PanneauDeBarre
    private let model: BarreDeFrappeModel
    private let hote: HoteDeBarre

    /// Appelé au clic sur une suggestion. Jamais pendant l'affichage.
    var onChoisir: ((SuggestionFrappe) -> Void)? {
        get { model.onChoisir }
        set { model.onChoisir = newValue }
    }

    init() {
        model = BarreDeFrappeModel()
        hote = HoteDeBarre(rootView: BarreDeFrappeView(model: model))
        panel = PanneauDeBarre(
            contentRect: NSRect(x: 0, y: 0,
                                width: BarreDeFrappePanel.largeur + 2 * BarreDeFrappePanel.marge,
                                height: BarreDeFrappePanel.hauteur + 2 * BarreDeFrappePanel.marge),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered, defer: false)
        panel.level = .floating
        // Sur tous les bureaux et par-dessus une application en plein écran : c'est
        // exactement là qu'on écrit dans un champ, et une barre qui manquerait dans
        // l'application plein écran serait une barre absente une fois sur deux.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // L'ombre est dessinée par SwiftUI : une ombre AppKit serait rectangulaire
        // autour d'un contenu transparent, comme le note `RecherchePanel`.
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = hote
    }

    var estVisible: Bool { panel.isVisible }

    func afficher(mot: String, suggestions: [SuggestionFrappe]) {
        model.mot = mot
        model.suggestions = suggestions
        positionner()
        panel.orderFrontRegardless()
    }

    func masquer() {
        panel.orderOut(nil)
    }

    /// Sous la barre des menus, centrée sur l'écran où se trouve le curseur, comme le
    /// panneau de recherche : avec deux écrans, `NSScreen.main` n'est pas forcément
    /// celui sur lequel on écrit.
    private func positionner() {
        let souris = NSEvent.mouseLocation
        let ecran = NSScreen.screens.first { NSMouseInRect(souris, $0.frame, false) } ?? NSScreen.main
        guard let ecran else { return }
        let zone = ecran.visibleFrame
        panel.setFrameOrigin(NSPoint(x: zone.midX - panel.frame.width / 2,
                                     y: zone.maxY - panel.frame.height))
    }
}

/// Ce que la barre montre : le mot en cours, puis jusqu'à trois suggestions. La
/// première est celle que Tab insère ; les autres se cliquent.
struct BarreDeFrappeView: View {
    @ObservedObject var model: BarreDeFrappeModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "character.textbox")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
            Text(model.mot)
                .font(.system(size: 13, weight: .semibold, design: .rounded))
                .lineLimit(1)
                .truncationMode(.head)
                .frame(maxWidth: 90, alignment: .leading)

            Divider().frame(height: 22)

            if model.suggestions.isEmpty {
                Text(l10n("barre.aucun_extrait"))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                ForEach(Array(model.suggestions.prefix(3).enumerated()), id: \.element.id) { rang, suggestion in
                    bouton(suggestion, premier: rang == 0)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(width: 640, height: 44)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.1)))
        .shadow(color: .black.opacity(0.25), radius: 16, y: 6)
        .padding(14)
    }

    private func bouton(_ suggestion: SuggestionFrappe, premier: Bool) -> some View {
        Button {
            model.onChoisir?(suggestion)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: suggestion.source == .dictionnaire
                    ? "book.closed" : "clock.arrow.circlepath")
                    .font(.system(size: 11))
                VStack(alignment: .leading, spacing: 1) {
                    Text(suggestion.titre)
                        .font(.system(size: 12, weight: premier ? .semibold : .regular))
                        .lineLimit(1)
                    if !suggestion.apercu.isEmpty {
                        Text(suggestion.apercu)
                            .font(.system(size: 10))
                            .foregroundStyle(premier
                                ? AnyShapeStyle(Color.white.opacity(0.85))
                                : AnyShapeStyle(.secondary))
                            .lineLimit(1)
                    }
                }
                if premier {
                    Text("Tab")
                        .font(.system(size: 9, weight: .bold, design: .rounded))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.22)))
                }
            }
            .frame(maxWidth: 150, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7)
                .fill(premier ? Color.accentColor : Color.primary.opacity(0.06)))
            .foregroundStyle(premier ? AnyShapeStyle(Color.white) : AnyShapeStyle(Color.primary))
        }
        .buttonStyle(.plain)
        .help(premier ? l10n("barre.aide_tab") : l10n("barre.aide_clic"))
    }
}
