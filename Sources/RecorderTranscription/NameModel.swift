import Foundation
import CLlama

/// The local language model behind `SpeakerNames` — Qwen3-4B (Apache-2.0) through llama.cpp
/// (`CLlama`), on this Mac only. Each question is short and closed; the answer is held to a JSON
/// grammar, sampled greedily (same input → same answer), with Qwen's thinking switched off (with it
/// the answers were no better on the 38 calls and ten times slower).
///
/// The prompts are the ones measured on 2026-11-05 (`names-test`); their examples are invented,
/// not taken from the calls they were checked on. Change a word here → re-run `names-test` on
/// real transcripts and compare.
public final class NameModel: SpeakerNames.NameOracle {
    private let llm: OpaquePointer

    /// Loads the model (~2.5 GB, memory-mapped; a few seconds). nil if it cannot be loaded.
    public init?(modelURL: URL, contextTokens: Int = 4096) {
        guard let llm = recorder_llm_load(modelURL.path, Int32(contextTokens)) else { return nil }
        self.llm = llm
    }

    deinit { recorder_llm_free(llm) }

    public func firstName(_ word: String, inLine line: String) -> (isName: Bool, nominative: String) {
        let json = ask(Self.lexical, "Word: «\(word)»\nIn the line: «\(line)»", Self.lexicalGrammar, 60)
        return ((json?["first_name"] as? Bool) ?? false, (json?["nominative"] as? String ?? "").trimmingCharacters(in: .whitespaces))
    }

    public func kind(of name: String, window: String) -> SpeakerNames.Kind {
        let json = ask(Self.kindPrompt, window + "\n\nThe name: «\(name)»", Self.kindGrammar, 20)
        return SpeakerNames.Kind(rawValue: json?["kind"] as? String ?? "") ?? .about
    }

    public func spokenTo(_ name: String, window: String) -> Bool {
        let json = ask(Self.check, window + "\n\nThe name: «\(name)»", Self.checkGrammar, 12)
        return (json?["spoken_to"] as? Bool) ?? false
    }

    private func ask(_ system: String, _ user: String, _ grammar: String, _ maxTokens: Int32) -> [String: Any]? {
        let prompt = "<|im_start|>system\n" + system + "<|im_end|>\n<|im_start|>user\n" + user
            + "<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
        var out = [CChar](repeating: 0, count: 512)
        let n = recorder_llm_complete(llm, prompt, grammar, maxTokens, &out, Int32(out.count))
        guard n > 0 else { return nil }
        let text = String(cString: out)
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
    }

    // MARK: - Prompts (measured 2026-11-05; see the type's comment before changing)

    public static let lexical = """
        Is the word a person's first name, a short or pet form of a first name, or a nickname used for a \
        person? Surnames, products, companies, places, AI assistants and ordinary words are NOT: greetings, \
        thanks, yes/no words, interjections and fillers (Ага, Угу, Неа, Ну, Окей, Блин, Ой, Спасибо, Привет, \
        Ладно), verbs, adjectives, nouns (Братец, Коллеги). Also give the name in the nominative case, in the \
        same form: Вань → Ваня, Тань → Таня, Кость → Костя, Дим → Дима, Петра → Пётр, Олю → Оля, \
        Наташе → Наташа, Игорь → Игорь, Влад → Влад.
        """

    public static let kindPrompt = """
        You read a short excerpt of a meeting transcript (speech recognition, so expect small errors). \
        One line is marked with >>. The user names a word from that line; it is a person's name. Classify it:
        - "address": the speaker of the marked line speaks TO that person and calls them by this name \
        («Таня, подскажи», «спасибо, Дим», «Thanks, Mark»);
        - "self": the speaker of the marked line introduces themselves with this name («это Рома», \
        «меня зовут Анна», «I'm Tom here»);
        - "about": the name belongs to someone talked ABOUT, not spoken to («Костя просил», «скажу Наташе», \
        «позовём его, Петра», «with Lisa yesterday»), or it is part of a list of names.

        """

    public static let check = """
        You read a short excerpt of a meeting transcript (speech recognition, so expect small errors). \
        One line is marked with >>. Question: in the marked line, does its speaker speak TO the person named \
        by the user — call them, ask or tell them something, thank or greet them? Answer false if the name is \
        only mentioned, repeated after someone else said it, confirmed, quoted, sung, or part of a list. Examples:
        «Оля, ты меня слышишь?» → true
        «Ну всё, спасибо, Дим. До завтра.» → true
        «— Пусть это возьмёт Петя, не Костя. — Петя, Петя, да.» → false (confirms who was mentioned)
        «Наташе, ей это не понравилось» → false (says something about Наташа)
        «Ой, Ваня, Ваня, где ж ты был? (a song)» → false
        «Thanks, Mark, see you.» → true
        """

    // GBNF of the JSON answers, as llama.cpp's own JSON-schema converter writes them.
    private static let space = #"space ::= | " " | "\n"{1,2} [ \t]{0,20}"#
    private static let boolean = #"boolean ::= ("true" | "false") space"#
    public static let lexicalGrammar = #"""
        root ::= "{" space first-name-kv "," space nominative-kv "}" space
        first-name-kv ::= "\"first_name\"" space ":" space boolean
        nominative-kv ::= "\"nominative\"" space ":" space nominative
        nominative ::= "\"" char{0,30} "\"" space
        char ::= [^"\\\x7F\x00-\x1F] | [\\] (["\\bfnrt] | "u" [0-9a-fA-F]{4})
        """# + "\n" + boolean + "\n" + space + "\n"
    public static let kindGrammar = #"""
        root ::= "{" space kind-kv "}" space
        kind-kv ::= "\"kind\"" space ":" space kind
        kind ::= ("\"address\"" | "\"self\"" | "\"about\"") space
        """# + "\n" + space + "\n"
    public static let checkGrammar = #"""
        root ::= "{" space spoken-to-kv "}" space
        spoken-to-kv ::= "\"spoken_to\"" space ":" space boolean
        """# + "\n" + boolean + "\n" + space + "\n"
}
