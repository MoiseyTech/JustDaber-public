import Foundation

/// Topics affect recognition hints only when explicitly selected. Never translate
/// a scientific term just because the same concept has a preferred English name.
public enum StudyFocus: String, CaseIterable, Codable, Sendable {
    case general = "General"
    case cell = "Cell biology"
    case genetics = "Genetics"
    case biochem = "Biochemistry"
    case body = "Human body"
    case nerves = "Neuroscience"

    public var hebrew: String {
        switch self {
        case .general: return "כללי"
        case .cell: return "ביולוגיה של התא"
        case .genetics: return "גנטיקה"
        case .biochem: return "ביוכימיה"
        case .body: return "מערכות הגוף"
        case .nerves: return "מערכת העצבים"
        }
    }
}

public struct VocabularyPreferences: Codable, Equatable, Sendable {
    public var brands = true
    public var biology = true
    public var focus: StudyFocus = .general
    public init() {}

    enum CodingKeys: String, CodingKey { case brands, biology, focus }

    /// Read each field on its own, so one unknown value never turns the others back on.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        brands = (try? c.decode(Bool.self, forKey: .brands)) ?? true
        biology = (try? c.decode(Bool.self, forKey: .biology)) ?? true
        focus = (try? c.decode(StudyFocus.self, forKey: .focus)) ?? .general
    }
}

public struct StudyTerm: Sendable, Identifiable {
    public let topic: StudyFocus
    public let name: String
    public let english: String
    public let russian: String
    public let variants: [String]
    public var id: String { name }

    init(_ topic: StudyFocus, _ name: String, _ english: String, _ russian: String, _ variants: [String] = []) {
        self.topic = topic
        self.name = name
        self.english = english
        self.russian = russian
        self.variants = variants
    }
}

public enum Vocabulary {
    /// `ordinaryWord` names are also everyday English words ("I had a notion"), so
    /// their plain spelling is never recapitalized.
    private static func brand(_ name: String, _ aliases: [String], ordinaryWord: Bool = false) -> DictionaryEntry {
        .init(spokenForms: ordinaryWord ? aliases : aliases + [name], writtenForm: name)
    }

    public static let brands = [
        brand("GitHub", ["גיטהאב", "גיטהאפ", "גיט האב", "גיט האפ", "гитхаб", "гит хаб"]),
        brand("WhatsApp", ["וואטסאפ", "ווטסאפ", "וואטס אפ", "ווטס אפ", "וואטסאפפ", "וותסאפ", "ווצאפ", "וואצאפ", "וצאפ", "ווטצאפ", "וואטצאפ", "ווצאף", "ווצעפ", "ווצעף", "ватсап", "вотсап", "ватсапп"]),
        brand("Google Meet", ["גוגל מיט", "גוגלמיט", "גוגל מית", "גוגלמית", "гугл мит"]),
        brand("Google Drive", ["גוגל דרייב", "גוגל דריב", "гугл драйв"]),
        brand("Google Docs", ["גוגל דוקס", "гугл докс"]),
        brand("Google Scholar", ["גוגל סקולר", "גוגל סקולאר", "гугл сколар"]),
        brand("ChatGPT", ["צ'אט ג'י פי טי", "צ׳אט ג׳י פי טי", "צאט גי פי טי", "צ'אט ג'יפיטי", "צ׳אט ג׳יפיטי", "צאט גיפיטי", "צ'אט GPT", "צ׳אט GPT", "чат джипити", "чат GPT", "Chat GPT"]),
        brand("Gemini", ["ג'מיני", "ג׳מיני", "גמיני", "джемини"]),
        brand("OpenAI", ["אופן איי איי", "אופן איי.איי", "אופן איי אי", "Open AI"]),
        brand("JustDaber", ["ג'אסט דבר", "ג׳אסט דבר", "ג'אסטדבר", "ג׳אסטדבר"]),
        brand("Superwhisper", ["סופר וויספר", "סופר ויספר", "סופרוויספר", "סופרווייספר"]),
        brand("MacBook", ["מקבוק", "מק בוק", "макбук"]),
        brand("AirPods", ["איירפודס", "אייר פודס", "эйрподс"]),
        brand("NotebookLM", ["נוטבוק אל אם", "נוטבוק אל אמ", "Notebook LM"]),
        brand("PubMed", ["פאבמד", "פאב מד", "пабмед"]),
        brand("Anki", ["אנקי", "анки"]),
        brand("Moodle", ["мудл"]),
        brand("Obsidian", ["אובסידיאן", "אובסידיין"], ordinaryWord: true),
        brand("Notion", ["נוטיון", "ноушен"], ordinaryWord: true)
    ]

    // Only unambiguous, explicit spellings are automatic. Related words are separate entries.
    public static let terms: [StudyTerm] = [
        .init(.cell, "מיטוכונדריה", "mitochondria", "митохондрии", ["מיטו כונדריה", "מיטוכונדרייה", "מיטוקונדריה"]),
        .init(.cell, "ריבוזום", "ribosome", "рибосома", ["ריבו זום"]),
        .init(.cell, "ציטופלזמה", "cytoplasm", "цитоплазма", ["ציטו פלזמה", "ציטופלסמה"]),
        .init(.cell, "ליזוזום", "lysosome", "лизосома", ["ליזו זום"]),
        .init(.cell, "ממברנה", "membrane", "мембрана", ["ממבראנה"]),
        .init(.cell, "קרום התא", "cell membrane", "клеточная мембрана"),
        .init(.cell, "גרעין התא", "cell nucleus", "ядро клетки"),
        .init(.cell, "מערכת גולג'י", "Golgi apparatus", "аппарат Гольджи", ["מערכת גולגי", "מערכת גולג׳י"]),
        .init(.cell, "רשתית אנדופלזמית", "endoplasmic reticulum", "эндоплазматическая сеть", ["רשתית אנדו פלזמית"]),
        .init(.cell, "אנדוציטוזה", "endocytosis", "эндоцитоз", ["אנדו ציטוזה"]),
        .init(.cell, "אקסוציטוזה", "exocytosis", "экзоцитоз", ["אקסו ציטוזה"]),
        .init(.cell, "אוסמוזה", "osmosis", "осмос"),
        .init(.cell, "דיפוזיה", "diffusion", "диффузия"),
        .init(.cell, "אפופטוזיס", "apoptosis", "апоптоз", ["אפו פטוזיס"]),
        .init(.genetics, "DNA", "DNA", "ДНК", ["די אן איי", "די אין איי", "די אנ איי", "די אן אי", "די.אן.איי", "דנ״א", "דנ\"א", "D N A"]),
        .init(.genetics, "RNA", "RNA", "РНК", ["אר אן איי", "אר.אן.איי", "אר אין איי", "אר אן אי", "רנ״א", "רנ\"א", "R N A"]),
        .init(.genetics, "mRNA", "mRNA", "мРНК", ["אמ אר אן איי", "m RNA"]),
        .init(.genetics, "tRNA", "tRNA", "тРНК", ["טי אר אן איי", "t RNA"]),
        .init(.genetics, "rRNA", "rRNA", "рРНК", ["אר אר אן איי", "r RNA"]),
        .init(.genetics, "מיטוזה", "mitosis", "митоз"),
        .init(.genetics, "מיוזה", "meiosis", "мейоз"),
        .init(.genetics, "כרומוזום", "chromosome", "хромосома", ["כרומו זום", "קרומוזום"]),
        .init(.genetics, "כרומטידה", "chromatid", "хроматида"),
        .init(.genetics, "נוקלאוטיד", "nucleotide", "нуклеотид", ["נוקלאו טיד", "נוקליאוטיד"]),
        .init(.genetics, "גנוטיפ", "genotype", "генотип", ["גנו טיפ"]),
        .init(.genetics, "פנוטיפ", "phenotype", "фенотип", ["פנו טיפ"]),
        .init(.genetics, "שעתוק", "transcription", "транскрипция"),
        .init(.genetics, "תרגום", "translation", "трансляция"),
        .init(.biochem, "ATP", "ATP", "АТФ", ["איי טי פי", "איי.טי.פי", "A T P"]),
        .init(.biochem, "ADP", "ADP", "АДФ", ["איי די פי", "A D P"]),
        .init(.biochem, "גליקוליזה", "glycolysis", "гликолиз", ["גליקו ליזה"]),
        .init(.biochem, "פוספוליפיד", "phospholipid", "фосфолипид", ["פוספו ליפיד"]),
        .init(.biochem, "חומצת אמינו", "amino acid", "аминокислота"),
        .init(.biochem, "אנזים", "enzyme", "фермент"),
        .init(.biochem, "קשר פפטידי", "peptide bond", "пептидная связь"),
        .init(.biochem, "נשימה תאית", "cellular respiration", "клеточное дыхание"),
        .init(.biochem, "מעגל קרבס", "Krebs cycle", "цикл Кребса"),
        .init(.biochem, "זרחון חמצוני", "oxidative phosphorylation", "окислительное фосфорилирование"),
        .init(.body, "הומאוסטזיס", "homeostasis", "гомеостаз", ["הומאו סטזיס", "הומיאוסטזיס", "הומאוסטאזיס"]),
        .init(.body, "המוגלובין", "hemoglobin", "гемоглобин", ["המו גלובין"]),
        .init(.body, "נפרון", "nephron", "нефрон", ["ניפרון"]),
        .init(.body, "נאדיות הריאה", "alveoli", "альвеолы лёгких"),
        .init(.body, "אבי העורקים", "aorta", "аорта"),
        .init(.body, "שריר הלב", "myocardium", "миокард"),
        .init(.body, "סרעפת", "diaphragm", "диафрагма"),
        .init(.body, "לבלב", "pancreas", "поджелудочная железа"),
        .init(.body, "לימפוציט", "lymphocyte", "лимфоцит", ["לימפו ציט"]),
        .init(.body, "אריתרוציט", "erythrocyte", "эритроцит", ["אריתרו ציט"]),
        .init(.body, "טסיות דם", "platelets", "тромбоциты"),
        .init(.nerves, "נוירון", "neuron", "нейрон"),
        .init(.nerves, "סינפסה", "synapse", "синапс", ["סינאפסה"]),
        .init(.nerves, "אקסון", "axon", "аксон"),
        .init(.nerves, "דנדריט", "dendrite", "дендрит", ["דנדרית"]),
        .init(.nerves, "פוטנציאל פעולה", "action potential", "потенциал действия"),
        .init(.nerves, "מיאלין", "myelin", "миелин"),
        .init(.nerves, "נוירוטרנסמיטר", "neurotransmitter", "нейромедиатор", ["נוירו טרנסמיטר"]),
        .init(.nerves, "אצטילכולין", "acetylcholine", "ацетилхолин", ["אצטיל כולין"]),
        .init(.nerves, "מערכת העצבים", "nervous system", "нервная система")
    ]

    public static let studyRules = terms.compactMap { term -> DictionaryEntry? in
        var forms = term.variants
        if term.name.first?.isASCII == true { forms.append(term.name) }
        guard !forms.isEmpty else { return nil }
        return DictionaryEntry(spokenForms: forms, writtenForm: term.name)
    }
}

public extension AppSettings {
    /// Known names and terms for the Hebrew sound check. A list that is off, or a term with a
    /// disabled personal rule, stays out.
    var checkedTerms: [SpokenTerm] {
        func isHebrew(_ s: String) -> Bool { s.contains { ("א"..."ת").contains($0) } && !s.contains { $0.isASCII && $0.isLetter } }
        let blocked = Set(dictionary.filter { !$0.isEnabled || $0.isPromptHintOnly }.map { $0.writtenForm.lowercased() })
        let entries = (vocabulary.biology ? Vocabulary.terms.map { ($0.name, isHebrew($0.name) ? [$0.name] : $0.variants) } : []) +
            (vocabulary.brands ? Vocabulary.brands.map { ($0.writtenForm, $0.spokenForms) } : [])
        return entries.compactMap { name, forms in
            let sounds = forms.filter { isHebrew($0) && !$0.contains("״") && !$0.contains("\"") }
            return sounds.isEmpty || blocked.contains(name.lowercased()) ? nil : SpokenTerm(written: name, sounds: sounds)
        }
    }

    func recognitionHints(for language: DictationLanguageMode) -> [String] {
        let personal = dictionary.filter(\.isEnabled).map(\.writtenForm)
        guard vocabulary.biology, vocabulary.focus != .general else { return Array(personal.prefix(12)) }
        let course = Vocabulary.terms.filter { $0.topic == vocabulary.focus }.map { term in
            switch language {
            case .russian: return term.russian
            case .english: return term.english
            case .hebrew, .mixed: return term.name
            }
        }
        var seen = Set<String>()
        return Array((Array(personal.prefix(6)) + course + Array(personal.dropFirst(6)))
            .filter { seen.insert($0.lowercased()).inserted }.prefix(12))
    }
}

extension DecodeOptions {
    /// Hebrew only, and only when text cleanup is on: a verbatim profile keeps what was recognised.
    public mutating func checkTerms(_ settings: AppSettings, cleanup: Bool = true) {
        guard language == .hebrew, cleanup else { return }
        checkedTerms = settings.checkedTerms
        protectedWords = settings.dictionary.flatMap(\.spokenForms)
    }
}
