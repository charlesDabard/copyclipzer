import AppKit
import SwiftUI

/// Le panneau de la liste pendant la frappe : la même `RechercheView` que le panneau
/// fn+Maj, dans une fenêtre qui ne prend JAMAIS le focus. Le champ de recherche y
/// affiche le mot en cours, la liste est celle du panneau, et Tab insère la première
/// ligne sans quitter le champ où l'on écrit.
private final class PanneauDeListe: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Le premier clic doit atteindre la ligne. Une fenêtre non clé ne l'envoie pas à ses
/// vues par défaut, et sans cette redéfinition il faudrait cliquer deux fois.
private final class HoteDeListe: NSHostingView<RechercheView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

final class PanneauListeDeFrappe {
    let modele = RechercheModel()
    private let panel: PanneauDeListe
    private let hote: HoteDeListe

    init() {
        modele.modeFrappe = true
        hote = HoteDeListe(rootView: RechercheView(model: modele))
        panel = PanneauDeListe(contentRect: NSRect(x: 0, y: 0, width: 552, height: 472),
                                styleMask: [.borderless, .nonactivatingPanel],
                                backing: .buffered, defer: false)
        panel.level = .floating
        // Sur tous les bureaux et par-dessus une application en plein écran : c'est
        // exactement là qu'on écrit dans un champ.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // L'ombre est dessinée par SwiftUI autour du contenu arrondi.
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = hote
        accorderLaTaille()
    }

    var estVisible: Bool { panel.isVisible }

    func afficher() {
        accorderLaTaille()
        positionner()
        panel.orderFrontRegardless()
    }

    func masquer() {
        panel.orderOut(nil)
    }

    private func accorderLaTaille() {
        hote.layoutSubtreeIfNeeded()
        let mesuree = hote.fittingSize
        panel.setContentSize(NSSize(width: max(340, mesuree.width),
                                    height: max(220, mesuree.height)))
    }

    /// Sous la barre des menus, centré sur l'écran où se trouve le curseur, comme le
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
