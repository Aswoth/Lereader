import Foundation
import JavaScriptCore
import CryptoKit

/// 书源 JS 执行日志（供错误提示与排查）。
@MainActor
final class LegadoExecutionLog: ObservableObject {
    static let shared = LegadoExecutionLog()
    @Published private(set) var entries: [String] = []

    func append(_ message: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        entries.append("[\(stamp)] \(message)")
        if entries.count > 200 { entries.removeFirst(entries.count - 200) }
    }

    func clear() { entries.removeAll() }
}

/// 阅读 3.0 的 JavaScriptCore 执行环境。
///
/// 说明：阅读 3.0 的 JS 是同步风格（`java.ajax` 直接返回结果），而 iOS 的网络请求是异步的。
/// 这里通过后台线程 + 信号量把异步请求桥接成同步调用；JS 一律在专用串行队列执行，
/// 不接触主线程，并设置 8 秒执行上限，避免死循环拖死 App。
final class LegadoJavaScriptEngine {
    static let shared = LegadoJavaScriptEngine()

    private let queue = DispatchQueue(label: "com.swiftread.legado.js", qos: .userInitiated, attributes: .concurrent)
    private let timeout: TimeInterval = 8

    func evaluateRule(_ code: String,
                      document: HTMLDocument?,
                      text: String?,
                      context: LegadoRuleContext) -> [String] {
        guard let html = document?.root.outerHTML ?? text else { return [] }
        return evaluate(code, result: html, context: context)
    }

    func evaluateRule(_ code: String,
                      nodes: [HTMLNode],
                      text: String?,
                      context: LegadoRuleContext) -> [String] {
        let html = nodes.map(\.outerHTML).joined()
        return evaluate(code, result: html.isEmpty ? (text ?? "") : html, context: context)
    }

    func evaluate(_ code: String, result input: String, context: LegadoRuleContext) -> [String] {
        var output: [String] = []
        let semaphore = DispatchSemaphore(value: 0)
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        queue.async {
            let js = JSContext()!
            var logs: [String] = []
            js.exceptionHandler = { _, exception in
                if let message = exception?.toString() {
                    logs.append("JS 异常: " + message)
                }
            }

            let consoleLog: @convention(block) (String) -> Void = { message in
                logs.append(message)
            }
            if let console = js.objectForKeyedSubscript("console") {
                console.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
            } else {
                let console = JSValue(newObjectIn: js)
                console?.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
                js.setObject(console, forKeyedSubscript: "console" as NSString)
            }

            js.setObject(input, forKeyedSubscript: "result" as NSString)
            js.setObject(context.baseURL?.absoluteString ?? "", forKeyedSubscript: "baseUrl" as NSString)
            js.setObject(context.page, forKeyedSubscript: "page" as NSString)
            js.setObject(context.source.name, forKeyedSubscript: "sourceName" as NSString)
            js.setObject(context.book, forKeyedSubscript: "book" as NSString)
            js.setObject(context.variables, forKeyedSubscript: "vars" as NSString)
            self.installJavaBridge(in: js, source: context.source)
            self.installPolyfills(in: js)
            JsoupBridge.install(in: js)
            self.installScriptLibrary(in: js, source: context.source)

            let value = js.evaluateScript(trimmed)
            if let value, !value.isUndefined, !value.isNull {
                if value.isArray {
                    if let array = value.toArray() as? [Any] {
                        output = array.map { "\($0)" }.filter { !$0.isEmpty }
                    }
                } else {
                    let string = value.toString() ?? ""
                    if !string.isEmpty, string != "undefined" { output = [string] }
                }
            }
            if output.isEmpty,
               let fallback = js.objectForKeyedSubscript("result"),
               !fallback.isUndefined, !fallback.isNull {
                let string = fallback.toString() ?? ""
                if !string.isEmpty, string != input { output = [string] }
            }
            if !logs.isEmpty {
                Task { @MainActor in
                    logs.forEach { LegadoExecutionLog.shared.append($0) }
                }
            }
            semaphore.signal()
        }

        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            Task { @MainActor in
                LegadoExecutionLog.shared.append("JS 执行超时（>\(Int(timeout))s），已放弃本次规则")
            }
            return []
        }
        return output
    }

    /// 执行返回结构化数据的脚本（exploreUrl 的分组数组）。
    /// 兼容三种写法：直接返回数组、把结果放进 `result`、最后用 JSON.stringify 返回字符串。
    func evaluateJSON(_ code: String, source: BookSource? = nil) -> Any? {
        var output: Any?
        let semaphore = DispatchSemaphore(value: 0)
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        queue.async {
            let js = JSContext()!
            var errors: [String] = []
            js.exceptionHandler = { _, exception in
                if let message = exception?.toString() { errors.append("JS 异常: " + message) }
            }
            let consoleLog: @convention(block) (String) -> Void = { message in
                errors.append(message)
            }
            let console = JSValue(newObjectIn: js)
            console?.setObject(consoleLog, forKeyedSubscript: "log" as NSString)
            js.setObject(console, forKeyedSubscript: "console" as NSString)
            self.installJavaBridge(in: js, source: source)
            self.installPolyfills(in: js)
            JsoupBridge.install(in: js)
            if let source { self.installScriptLibrary(in: js, source: source) }

            var jsonString: String?
            let value = js.evaluateScript(trimmed)
            if let value, !value.isUndefined, !value.isNull {
                if value.isString {
                    jsonString = value.toString()
                } else {
                    js.setObject(value, forKeyedSubscript: "__v" as NSString)
                    jsonString = js.evaluateScript("JSON.stringify(__v)")?.toString()
                }
            }
            if jsonString == nil || jsonString == "undefined" || jsonString == "null" {
                for name in ["result", "sort", "list"] {
                    if let variable = js.objectForKeyedSubscript(name), !variable.isUndefined, !variable.isNull {
                        js.setObject(variable, forKeyedSubscript: "__v" as NSString)
                        if let string = js.evaluateScript("JSON.stringify(__v)")?.toString(),
                           string != "undefined", string != "null" {
                            jsonString = string
                            break
                        }
                    }
                }
            }
            if let jsonString, let data = jsonString.data(using: .utf8),
               let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
                output = object
            }
            if !errors.isEmpty {
                Task { @MainActor in errors.forEach { LegadoExecutionLog.shared.append($0) } }
            }
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + timeout)
        return output
    }

    // MARK: - java.* 兼容层

    /// 注入 `Packages.*` 等运行时垫片。
    ///
    /// 阅读 3.0 的部分书源会用 `new Packages.java.util.ArrayList()` 收集结果，
    /// JavaScriptCore 没有这个命名空间，不垫就会立刻抛异常。
    private func installPolyfills(in js: JSContext) {
        let prelude = """
        var Packages = (typeof Packages === 'undefined') ? {} : Packages;
        Packages.java = Packages.java || {};
        Packages.java.util = Packages.java.util || {};
        Packages.java.util.ArrayList = function () { return []; };
        Packages.java.util.HashMap = function () { return {}; };
        Packages.java.util.Arrays = { asList: function () { return Array.prototype.slice.call(arguments); } };
        Packages.java.lang = Packages.java.lang || {};
        Packages.java.lang.String = String;
        Packages.java.lang.System = { currentTimeMillis: function () { return Date.now(); } };
        var java = (typeof java === 'undefined') ? {} : java;
        java.util = java.util || Packages.java.util;
        java.lang = java.lang || Packages.java.lang;
        var __vars = {};
        java.__vars = __vars;
        function __resp(raw) {
            var o = {};
            try { o = JSON.parse(raw) || {}; } catch (e) { o = {}; }
            return {
                code: o.code || 0,
                body: function () { return o.body || ''; },
                headers: function () { return o.headers || {}; },
                toString: function () { return o.body || ''; }
            };
        }
        // java.get(key) 取书源变量；java.get(url, headers) 发 HTTP GET（阅读 3.0 的两种用法）。
        java.get = function (a, b) {
            if (b === undefined) { return __vars[a] || ''; }
            return __resp(java.__http('GET', String(a), '', JSON.stringify(b || {})));
        };
        java.post = function (url, body, headers) {
            return __resp(java.__http('POST', String(url), String(body === undefined ? '' : body),
                                      JSON.stringify(headers || {})));
        };
        java.put = function (key, value) { __vars[key] = value; return value; };
        java.log = function (m) { if (typeof console !== 'undefined' && console.log) console.log(m); };
        java.timeFormat = function (ts) {
            var d = new Date(Number(ts) || 0);
            if (isNaN(d.getTime())) return '';
            return d.getFullYear() + '/' + (d.getMonth() + 1) + '/' + d.getDate();
        };
        """
        js.evaluateScript(prelude)
    }

    /// 注入 `jsLib`（书源自带的工具函数库）。
    ///
    /// 阅读 3.0 书源大量依赖 jsLib 里的 `cover()`、`words()`、`getCover()` 等函数，
    /// 不注入的话这些规则会直接抛 `xxx is not defined`，表现为「分类能取、封面/详情为空」。
    private func installScriptLibrary(in js: JSContext, source: BookSource) {
        let library = source.string("jsLib")
        guard !library.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        js.evaluateScript(library)
    }

    private func installJavaBridge(in js: JSContext, source: BookSource?) {
        let java = JSValue(newObjectIn: js)
        let baseHeaders = source.map { BookSourceService.shared.parseHeaders($0.header) } ?? [:]
        let referer = source?.sourceURL
        let ajax: @convention(block) (String) -> String = { url in
            (try? BookSourceNetwork.shared.fetchSync(urlString: url,
                                                     headers: baseHeaders,
                                                     charset: source?.string("charset"))) ?? ""
        }
        // HTTP 响应对象：阅读 3.0 的 `java.get/post` 返回结构，调用方会 `.body()`。
        let httpRequest: @convention(block) (String, String, String, String) -> String = { method, url, body, headersJSON in
            var headers = baseHeaders
            if let data = headersJSON.data(using: .utf8),
               let extra = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for (key, value) in extra { headers["\(key)"] = "\(value)" }
            }
            var payload: [String: Any] = ["code": 0, "body": "", "headers": [String: String]()]
            do {
                let response = try BookSourceNetwork.shared.fetchSyncResponse(urlString: url,
                                                                             method: method,
                                                                             body: body.isEmpty ? nil : body,
                                                                             headers: headers,
                                                                             referer: referer)
                payload["code"] = response.statusCode
                payload["body"] = response.text
            } catch {
                payload["body"] = ""
                payload["code"] = -1
                payload["error"] = error.localizedDescription
            }
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let text = String(data: data, encoding: .utf8) else { return "{\"code\":-1,\"body\":\"\"}" }
            return text
        }
        // 书源对象：`source.getKey()`、`source.getVariable()`、`source.name`
        if let source {
            let sourceObject = JSValue(newObjectIn: js)
            let getKey: @convention(block) () -> String = { source.sourceURL }
            let getVariable: @convention(block) () -> String = { "" }
            let getName: @convention(block) () -> String = { source.name }
            sourceObject?.setObject(source.sourceURL, forKeyedSubscript: "bookSourceUrl" as NSString)
            sourceObject?.setObject(source.name, forKeyedSubscript: "bookSourceName" as NSString)
            sourceObject?.setObject(getKey, forKeyedSubscript: "getKey" as NSString)
            sourceObject?.setObject(getVariable, forKeyedSubscript: "getVariable" as NSString)
            sourceObject?.setObject(getName, forKeyedSubscript: "getName" as NSString)
            js.setObject(sourceObject, forKeyedSubscript: "source" as NSString)
        }
        java?.setObject(httpRequest, forKeyedSubscript: "__http" as NSString)
        let base64Decode: @convention(block) (String) -> String = { value in
            guard let data = Data(base64Encoded: value) else { return "" }
            return String(data: data, encoding: .utf8) ?? ""
        }
        let base64Encode: @convention(block) (String) -> String = { value in
            Data(value.utf8).base64EncodedString()
        }
        let urlEncode: @convention(block) (String) -> String = { value in
            value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? value
        }
        let md5: @convention(block) (String) -> String = { value in
            let digest = Insecure.MD5.hash(data: Data(value.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }
        let html2Text: @convention(block) (String) -> String = { value in
            HTMLDocument.parse(value).root.textContent
        }
        let getString: @convention(block) (String) -> String = { selector in
            let doc = HTMLDocument.parse(self.inputProxy(js))
            return doc.select(selector).map(\.textContent).joined()
        }

        java?.setObject(ajax, forKeyedSubscript: "ajax" as NSString)
        java?.setObject(base64Decode, forKeyedSubscript: "base64Decode" as NSString)
        java?.setObject(base64Encode, forKeyedSubscript: "base64Encode" as NSString)
        java?.setObject(urlEncode, forKeyedSubscript: "urlEncode" as NSString)
        java?.setObject(md5, forKeyedSubscript: "md5Encode" as NSString)
        java?.setObject(html2Text, forKeyedSubscript: "htmlFormat" as NSString)
        java?.setObject(getString, forKeyedSubscript: "getString" as NSString)
        js.setObject(java, forKeyedSubscript: "java" as NSString)
    }

    private func inputProxy(_ js: JSContext) -> String {
        js.objectForKeyedSubscript("result")?.toString() ?? ""
    }
}
