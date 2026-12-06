import Foundation

/// 최소 xacro 전개기 — `vendor/robotis-op2-common/urdf/*.xacro` 를 ROS 없이 읽는다.
///
/// # 왜 직접 구현하나
/// 로봇의 기구(링크 길이·축·질량)는 ROBOTIS 가 배포한 URDF 가 **단일 진실 원천**이다.
/// 종전엔 그 값을 Swift 코드에 손으로 옮겨 적어 두 곳이 따로 놀 수 있었다. ROS 의
/// `xacro` 도구를 빌드에 끌어들이는 대신, 이 파일들이 실제로 쓰는 기능만 구현한다.
///
/// # 지원 범위
/// - `<xacro:property name value>` — 숫자 상수.
/// - `<xacro:macro name params>` + `<xacro:NAME .../>` 호출 (문자열 인자 바인딩).
/// - `<xacro:include filename>` — `$(find pkg)/urdf/X` 는 **같은 디렉터리의 X** 로 해석.
/// - `${...}` — 사칙연산·괄호·단항 부호·property/인자 참조.
///
/// 지원하지 않는 것(조건문 `xacro:if`, 블록 인자 `*name`, 기본값 `a:=1`, 수학 함수)을
/// 만나면 조용히 넘어가지 않고 오류를 던진다 — 잘못 전개된 모델로 로봇을 그리느니
/// 로드에 실패해 폴백하는 편이 안전하다.
public enum XacroExpander {

    public enum Error: Swift.Error, CustomStringConvertible, Equatable {
        case unreadable(String)
        case includeNotFound(String)
        case undefinedMacro(String)
        case missingMacroArgument(macro: String, param: String)
        case unsupported(String)
        case badExpression(String)
        case includeCycle(String)

        public var description: String {
            switch self {
            case .unreadable(let f): return "xacro: cannot read \(f)"
            case .includeNotFound(let f): return "xacro: include not found: \(f)"
            case .undefinedMacro(let m): return "xacro: undefined macro '\(m)'"
            case .missingMacroArgument(let m, let p):
                return "xacro: macro '\(m)' missing argument '\(p)'"
            case .unsupported(let what): return "xacro: unsupported feature: \(what)"
            case .badExpression(let e): return "xacro: bad expression '\(e)'"
            case .includeCycle(let f): return "xacro: include cycle at \(f)"
            }
        }
    }

    /// xacro 파일을 전개해 순수 URDF `<robot>` 요소를 돌려준다.
    public static func expand(fileURL: URL) throws -> XMLElement {
        var ctx = Context()
        let root = try loadRoot(fileURL)
        let out = XMLElement(name: "robot")
        if let name = root.attribute(forName: "name")?.stringValue {
            out.addAttribute(XMLNode.attribute(withName: "name", stringValue: name) as! XMLNode)
        }
        ctx.includeStack = [fileURL.standardizedFileURL.path]
        try expandChildren(of: root, into: out, scope: [:], ctx: &ctx,
                           baseDir: fileURL.deletingLastPathComponent())
        return out
    }

    // MARK: - Internals

    private struct Macro {
        let params: [String]
        let body: XMLElement
        let baseDir: URL
    }

    private struct Context {
        var properties: [String: Double] = [:]
        var macros: [String: Macro] = [:]
        var includeStack: [String] = []
    }

    private static func loadRoot(_ url: URL) throws -> XMLElement {
        guard let data = try? Data(contentsOf: url),
              let doc = try? XMLDocument(data: data, options: []),
              let root = doc.rootElement() else {
            throw Error.unreadable(url.lastPathComponent)
        }
        return root
    }

    private static func expandChildren(of element: XMLElement,
                                       into out: XMLElement,
                                       scope: [String: String],
                                       ctx: inout Context,
                                       baseDir: URL) throws {
        for node in element.children ?? [] {
            guard let child = node as? XMLElement, let name = child.name else { continue }
            guard name.hasPrefix("xacro:") else {
                // 일반 URDF 요소 — 속성 치환 후 자식 재귀.
                let copy = XMLElement(name: name)
                for attr in child.attributes ?? [] {
                    guard let key = attr.name else { continue }
                    let value = try substitute(attr.stringValue ?? "", scope: scope, ctx: ctx)
                    copy.addAttribute(XMLNode.attribute(withName: key, stringValue: value) as! XMLNode)
                }
                try expandChildren(of: child, into: copy, scope: scope, ctx: &ctx, baseDir: baseDir)
                out.addChild(copy)
                continue
            }

            let directive = String(name.dropFirst("xacro:".count))
            switch directive {
            case "property":
                guard let key = child.attribute(forName: "name")?.stringValue,
                      let raw = child.attribute(forName: "value")?.stringValue else {
                    throw Error.unsupported("property without name/value")
                }
                let text = try substitute(raw, scope: scope, ctx: ctx)
                guard let value = Double(text.trimmingCharacters(in: .whitespaces)) else {
                    throw Error.unsupported("non-numeric property '\(key)'")
                }
                ctx.properties[key] = value

            case "macro":
                guard let macroName = child.attribute(forName: "name")?.stringValue else {
                    throw Error.unsupported("macro without name")
                }
                let params = (child.attribute(forName: "params")?.stringValue ?? "")
                    .split(whereSeparator: { $0 == " " || $0 == "\t" || $0 == "\n" })
                    .map(String.init)
                if let odd = params.first(where: { $0.contains("*") || $0.contains(":=") || $0.contains("^") }) {
                    throw Error.unsupported("macro param '\(odd)' in '\(macroName)'")
                }
                ctx.macros[macroName] = Macro(params: params, body: child, baseDir: baseDir)

            case "include":
                guard let raw = child.attribute(forName: "filename")?.stringValue else {
                    throw Error.unsupported("include without filename")
                }
                // `$(find pkg)/urdf/x.xacro` → 같은 디렉터리의 x.xacro.
                let fileName = (raw as NSString).lastPathComponent
                let url = baseDir.appendingPathComponent(fileName)
                let key = url.standardizedFileURL.path
                guard FileManager.default.fileExists(atPath: key) else {
                    throw Error.includeNotFound(fileName)
                }
                guard !ctx.includeStack.contains(key) else { throw Error.includeCycle(fileName) }
                ctx.includeStack.append(key)
                defer { ctx.includeStack.removeLast() }
                let included = try loadRoot(url)
                try expandChildren(of: included, into: out, scope: scope, ctx: &ctx,
                                   baseDir: url.deletingLastPathComponent())

            case "if", "unless", "arg", "element", "attribute", "insert_block":
                throw Error.unsupported("xacro:\(directive)")

            default:
                // 매크로 호출.
                guard let macro = ctx.macros[directive] else {
                    throw Error.undefinedMacro(directive)
                }
                var local: [String: String] = [:]
                for p in macro.params {
                    guard let raw = child.attribute(forName: p)?.stringValue else {
                        throw Error.missingMacroArgument(macro: directive, param: p)
                    }
                    local[p] = try substitute(raw, scope: scope, ctx: ctx)
                }
                try expandChildren(of: macro.body, into: out, scope: local, ctx: &ctx,
                                   baseDir: macro.baseDir)
            }
        }
    }

    /// 문자열 안의 모든 `${...}` 를 평가해 치환. `$(...)`(ROS substitution)은 그대로 둔다.
    static func substitute(_ text: String,
                           scope: [String: String],
                           properties: [String: Double]) throws -> String {
        guard text.contains("${") else { return text }
        var out = ""
        var rest = Substring(text)
        while let open = rest.range(of: "${") {
            out += rest[rest.startIndex..<open.lowerBound]
            let after = rest[open.upperBound...]
            guard let close = after.firstIndex(of: "}") else { throw Error.badExpression(text) }
            let expr = String(after[after.startIndex..<close]).trimmingCharacters(in: .whitespaces)
            // 문자열 인자 단독 참조(`${parent}`)는 그대로 대입.
            if let s = scope[expr], Double(s) == nil {
                out += s
            } else {
                let value = try evaluate(expr, scope: scope, properties: properties)
                out += format(value)
            }
            rest = after[after.index(after: close)...]
        }
        out += rest
        return out
    }

    private static func substitute(_ text: String, scope: [String: String], ctx: Context) throws -> String {
        try substitute(text, scope: scope, properties: ctx.properties)
    }

    /// 정수면 정수로, 아니면 왕복 가능한 정밀도로.
    private static func format(_ v: Double) -> String {
        if v == v.rounded(), abs(v) < 1e15 { return String(Int64(v)) }
        return String(format: "%.17g", v)
    }

    // MARK: - Expression evaluator (recursive descent)

    /// `+ - * /`, 괄호, 단항 `+/-`, 숫자, 식별자(property·숫자 인자).
    static func evaluate(_ expr: String,
                         scope: [String: String] = [:],
                         properties: [String: Double] = [:]) throws -> Double {
        var parser = ExprParser(text: Array(expr), scope: scope, properties: properties, source: expr)
        let v = try parser.parseSum()
        parser.skipSpaces()
        guard parser.pos == parser.text.count else { throw Error.badExpression(expr) }
        return v
    }

    private struct ExprParser {
        let text: [Character]
        let scope: [String: String]
        let properties: [String: Double]
        let source: String
        var pos = 0

        mutating func skipSpaces() {
            while pos < text.count, text[pos] == " " || text[pos] == "\t" { pos += 1 }
        }

        mutating func parseSum() throws -> Double {
            var v = try parseProduct()
            while true {
                skipSpaces()
                guard pos < text.count else { return v }
                if text[pos] == "+" { pos += 1; v += try parseProduct() }
                else if text[pos] == "-" { pos += 1; v -= try parseProduct() }
                else { return v }
            }
        }

        mutating func parseProduct() throws -> Double {
            var v = try parseUnary()
            while true {
                skipSpaces()
                guard pos < text.count else { return v }
                if text[pos] == "*" { pos += 1; v *= try parseUnary() }
                else if text[pos] == "/" {
                    pos += 1
                    let d = try parseUnary()
                    guard d != 0 else { throw Error.badExpression(source) }
                    v /= d
                } else { return v }
            }
        }

        mutating func parseUnary() throws -> Double {
            skipSpaces()
            guard pos < text.count else { throw Error.badExpression(source) }
            if text[pos] == "-" { pos += 1; return -(try parseUnary()) }
            if text[pos] == "+" { pos += 1; return try parseUnary() }
            return try parseAtom()
        }

        mutating func parseAtom() throws -> Double {
            skipSpaces()
            guard pos < text.count else { throw Error.badExpression(source) }
            let c = text[pos]
            if c == "(" {
                pos += 1
                let v = try parseSum()
                skipSpaces()
                guard pos < text.count, text[pos] == ")" else { throw Error.badExpression(source) }
                pos += 1
                return v
            }
            if c.isNumber || c == "." {
                let start = pos
                while pos < text.count, text[pos].isNumber || text[pos] == "." { pos += 1 }
                // 지수 표기 (1e-3).
                if pos < text.count, text[pos] == "e" || text[pos] == "E" {
                    var p = pos + 1
                    if p < text.count, text[p] == "+" || text[p] == "-" { p += 1 }
                    if p < text.count, text[p].isNumber {
                        while p < text.count, text[p].isNumber { p += 1 }
                        pos = p
                    }
                }
                guard let v = Double(String(text[start..<pos])) else {
                    throw Error.badExpression(source)
                }
                return v
            }
            if c.isLetter || c == "_" {
                let start = pos
                while pos < text.count, text[pos].isLetter || text[pos].isNumber || text[pos] == "_" {
                    pos += 1
                }
                let name = String(text[start..<pos])
                skipSpaces()
                if pos < text.count, text[pos] == "(" {
                    throw Error.unsupported("function call '\(name)(…)' in '\(source)'")
                }
                if let s = scope[name], let v = Double(s) { return v }
                if let v = properties[name] { return v }
                throw Error.badExpression(source)
            }
            throw Error.badExpression(source)
        }
    }
}
