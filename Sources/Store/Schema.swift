import Foundation

/// Migrations par `PRAGMA user_version`, la convention relevée dans Deck.
/// Chaque version est une fonction qui ne s'applique qu'une fois, dans l'ordre.
enum Schema {
    static let currentVersion: Int32 = 7

    static func migrate(_ db: Database) throws {
        if db.userVersion < 1 {
            try db.transaction { try v1(db) }
            db.userVersion = 1
        }
        if db.userVersion < 2 {
            try db.transaction { try v2(db) }
            db.userVersion = 2
        }
        if db.userVersion < 3 {
            try db.transaction { try v3(db) }
            db.userVersion = 3
        }
        if db.userVersion < 4 {
            try db.transaction { try v4(db) }
            db.userVersion = 4
        }
        if db.userVersion < 5 {
            try db.transaction { try v5(db) }
            db.userVersion = 5
        }
        if db.userVersion < 6 {
            try db.transaction { try v6(db) }
            db.userVersion = 6
        }
        if db.userVersion < 7 {
            try db.transaction { try v7(db) }
            db.userVersion = 7
        }
    }

    /// Le dictionnaire personnel, table séparée et non des lignes d'historique.
    ///
    /// Trois raisons, et chacune suffirait. Une entrée du dictionnaire survit à
    /// `purge` et à la rétention, qui ne doivent jamais emporter un texte que
    /// l'utilisateur a écrit exprès. Elle ne doit pas apparaître dans la liste de
    /// l'historique ni compter dans sa taille. Et son raccourci est un champ à part,
    /// que l'historique n'a pas.
    static func v4(_ db: Database) throws {
        try db.exec("""
        CREATE TABLE dictionnaire (
          id         TEXT PRIMARY KEY,
          motCle     TEXT NOT NULL,
          texte      TEXT NOT NULL,
          createdAt  DOUBLE NOT NULL,
          modifiedAt DOUBLE NOT NULL
        );

        CREATE INDEX dictionnaire_mot ON dictionnaire(motCle);
        """)
    }

    /// La colonne de recherche repliée, pour la barre de frappe.
    ///
    /// Le tokenizer `trigram` de SQLite ne sait pas ignorer les accents : « ecole » ne
    /// trouve pas « École ». L'option `remove_diacritics` du tokenizer n'existe pas dans
    /// la SQLite livrée avec macOS 15, et l'application vise macOS 13 : s'appuyer dessus
    /// ferait échouer la migration à l'ouverture de la base, mesuré en CI le 2026-12-13.
    ///
    /// On stocke donc à côté de chaque entrée son titre et son texte repliés (casse et
    /// accents), et la barre interroge cette colonne en préfixe. Elle est remplie ici
    /// pour tout l'historique existant, puis à chaque insertion et à chaque OCR. Le FTS
    /// du panneau garde son tokenizer d'origine, inchangé.
    static func v5(_ db: Database) throws {
        try db.exec("ALTER TABLE item ADD COLUMN searchNormalise TEXT")
        try remplirLaRechercheRepliee(db)
    }

    /// Réparation d'une base restée en v5 sans la colonne.
    ///
    /// La v5 a d'abord été essayée localement sous une autre forme, qui ajoutait une
    /// option de tokenizer absente de la SQLite de macOS 15 : la base de développement
    /// est donc en v5, avec l'index recréé mais sans `searchNormalise`. Une version
    /// publiée ne doit jamais laisser une telle base en plan, même si elle n'existe que
    /// sur ce Mac. Cette v6 rend la migration idempotente : elle ajoute la colonne si
    /// elle manque et remplit les lignes qui n'ont pas encore leur forme repliée.
    /// Une base neuve passe par la v5 puis ne trouve rien à faire ici.
    static func v6(_ db: Database) throws {
        let colonnes = try nomsDeColonnes(db, table: "item")
        if !colonnes.contains("searchNormalise") {
            try db.exec("ALTER TABLE item ADD COLUMN searchNormalise TEXT")
        }
        try remplirLaRechercheRepliee(db)
    }

    /// Recalcule TOUTES les formes repliées, pas seulement les manquantes.
    ///
    /// La première écriture de la colonne collait « titre + espace + texte » sans
    /// filtrer le titre vide : les images OCRisées et toutes les entrées sans titre
    /// commençaient donc par une espace, et aucun préfixe tapé ne les rencontrait.
    /// Mesuré sur la base réelle le 2026-12-13 : 103 entrées. Une v7 plutôt qu'un
    /// rattrapage discret, pour que la correction soit datée dans le schéma.
    static func v7(_ db: Database) throws {
        try remplirLaRechercheRepliee(db, seulementLesNulles: false)
    }

    private static func remplirLaRechercheRepliee(_ db: Database,
                                                  seulementLesNulles: Bool = true) throws
    {
        let filtre = seulementLesNulles ? "WHERE searchNormalise IS NULL" : ""
        let lignes = try db.query("SELECT id, title, searchText FROM item \(filtre)")
        for ligne in lignes {
            guard case let .text(id)? = ligne["id"] else { continue }
            func texte(_ cle: String) -> String {
                if case let .text(valeur)? = ligne[cle] { return valeur }
                return ""
            }
            try db.run("UPDATE item SET searchNormalise = ? WHERE id = ?",
                       [.text(texteNormalise(titre: texte("title"), texte: texte("searchText"))),
                        .text(id)])
        }
    }

    private static func nomsDeColonnes(_ db: Database, table: String) throws -> [String] {
        try db.query("PRAGMA table_info(\(table))").compactMap { ligne -> String? in
            if case let .text(nom)? = ligne["name"] { return nom }
            return nil
        }
    }

    /// Le marqueur du passage à l'OCR, pour les entrées image.
    ///
    /// Il distingue DEUX états qu'un `searchText` vide confondrait : « image pas encore
    /// passée à l'OCR » (0) et « OCR fait, même s'il n'a rien trouvé » (1). Sans lui, le
    /// rattrapage du lancement relirait indéfiniment la charge utile de toute image dont
    /// l'OCR n'a rien tiré, à chaque démarrage, pour toujours. Le défaut vaut 0 sur les
    /// entrées déjà en base, ce qui les met naturellement dans la file du rattrapage.
    private static func v3(_ db: Database) throws {
        try db.exec("ALTER TABLE item ADD COLUMN ocrFait INTEGER NOT NULL DEFAULT 0")
    }

    /// La vignette d'une entrée image, en JPEG, 192 px de côté au plus.
    ///
    /// Elle vit sur `item`, avec les métadonnées, et NON sur `payload`. C'est
    /// délibérément l'inverse de la séparation de la v1, et pour la même raison : le
    /// menu fait un `SELECT *` sur cinq cents lignes, et il doit pouvoir dessiner les
    /// images sans jamais lire une charge utile.
    ///
    /// Le format et le seuil sont MESURÉS, et deux prévisions ont été fausses avant
    /// d'y arriver, ce qui est la raison d'écrire les chiffres ici plutôt qu'une
    /// intention. Mesure du 2026-09-01 sur les vingt-trois images de la base réelle :
    ///
    /// - PNG, plafond appliqué aux POINTS : 21 à 43 Ko la vignette. `NSImage.size` est
    ///   en points, donc sur un écran Retina le bitmap sortait deux fois trop grand.
    /// - PNG, plafond appliqué aux PIXELS : 483 Ko au total, jusqu'à 61 Ko l'unité. Le
    ///   PNG est sans perte, il ne compresse donc pas le photographique.
    /// - JPEG 0,7, plafond en pixels : 202 Ko au total, 8,8 Ko en moyenne, 15 Ko au
    ///   pire. C'est ce qui est livré.
    ///
    /// Pire cas assumé et chiffré : cinq cents entrées TOUTES images, soit environ
    /// 4,4 Mo au `SELECT` du menu, et il faut cinq cents copies d'images d'affilée
    /// pour l'atteindre.
    private static func v2(_ db: Database) throws {
        try db.exec("ALTER TABLE item ADD COLUMN thumb BLOB")
    }

    /// Deux tables plus un index plein texte. La séparation métadonnées / charge
    /// utile est délibérée : afficher dix lignes ne doit jamais charger dix images.
    private static func v1(_ db: Database) throws {
        try db.exec("""
        CREATE TABLE item (
          id             TEXT PRIMARY KEY,
          createdAt      DOUBLE  NOT NULL,
          modifiedAt     DOUBLE  NOT NULL,
          deviceID       TEXT    NOT NULL,
          kind           TEXT    NOT NULL,
          title          TEXT    NOT NULL,
          searchText     TEXT,
          contentHash    TEXT    NOT NULL,
          byteSize       INTEGER NOT NULL,
          sourceBundleID TEXT,
          pinned         INTEGER NOT NULL DEFAULT 0,
          isRemote       INTEGER NOT NULL DEFAULT 0
        );

        CREATE UNIQUE INDEX item_hash ON item(contentHash);
        CREATE INDEX item_recent ON item(createdAt DESC);

        CREATE TABLE payload (
          itemID   TEXT PRIMARY KEY REFERENCES item(id) ON DELETE CASCADE,
          uti      TEXT NOT NULL,
          data     BLOB,
          filePath TEXT
        );

        CREATE VIRTUAL TABLE item_fts USING fts5(
          title, searchText,
          content='item', content_rowid='rowid',
          tokenize='trigram'
        );

        CREATE TRIGGER item_ai AFTER INSERT ON item BEGIN
          INSERT INTO item_fts(rowid, title, searchText)
          VALUES (new.rowid, new.title, new.searchText);
        END;

        CREATE TRIGGER item_ad AFTER DELETE ON item BEGIN
          INSERT INTO item_fts(item_fts, rowid, title, searchText)
          VALUES('delete', old.rowid, old.title, old.searchText);
        END;

        CREATE TRIGGER item_au AFTER UPDATE ON item BEGIN
          INSERT INTO item_fts(item_fts, rowid, title, searchText)
          VALUES('delete', old.rowid, old.title, old.searchText);
          INSERT INTO item_fts(rowid, title, searchText)
          VALUES (new.rowid, new.title, new.searchText);
        END;
        """)
    }
}
