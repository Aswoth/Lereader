import Foundation

/// 离线单元测试：不访问网络，只验证规则引擎的行为。
///
/// 运行：tools/source-compat/test.sh
@main
struct UnitTests {
    static var passed = 0
    static var failed = 0

    static func check(_ name: String, _ actual: String, _ expected: String) {
        if actual == expected {
            passed += 1
            print("  ✓ \(name)")
        } else {
            failed += 1
            print("  ✗ \(name)\n      期望: \(expected)\n      实际: \(actual)")
        }
    }

    static func checkContains(_ name: String, _ actual: String, _ needle: String) {
        if actual.contains(needle) {
            passed += 1
            print("  ✓ \(name)")
        } else {
            failed += 1
            print("  ✗ \(name)\n      期望包含: \(needle)\n      实际: \(actual)")
        }
    }

    static let html = """
    <html><body>
      <div id="content" class="box main">
        <p class="line">第一段</p>
        <p class="line">第二段</p>
        <a href="/book/1.html" title="书一">书一</a>
        <a href="https://example.com/book/2.html">书二</a>
      </div>
      <div class="item" data-id="42"><span class="name">条目</span></div>
      <div class="item special"><span class="name">条目二</span></div>
    </body></html>
    """

    static func main() {
        let document = HTMLDocument.parse(html)
        let source = BookSource.placeholder
        let context = LegadoRuleContext(source: source,
                                        baseURL: URL(string: "https://example.com/"))

        print("XPath")
        check("//p[@class='line']/text()",
              XPathEngine.evaluate("//p[@class='line']/text()", in: document.root)
                .map(\.textContent).joined(separator: "|"),
              "第一段|第二段")
        check("//a/@href",
              XPathEngine.evaluate("//a/@href", in: document.root)
                .map(\.textContent).joined(separator: "|"),
              "/book/1.html|https://example.com/book/2.html")
        check("//div[@id='content']//p 数量",
              "\(XPathEngine.evaluate("//div[@id='content']//p", in: document.root).count)",
              "2")
        check("/html/body/div[2]/span/text()",
              XPathEngine.evaluate("/html/body/div[2]/span/text()", in: document.root)
                .map(\.textContent).joined(separator: "|"),
              "条目")
        check("//*[@data-id='42']",
              XPathEngine.evaluate("//*[@data-id='42']", in: document.root).first?.tag ?? "",
              "div")
        check("//div[contains(@class,'special')]/span/text()",
              XPathEngine.evaluate("//div[contains(@class,'special')]/span/text()", in: document.root)
                .map(\.textContent).joined(separator: "|"),
              "条目二")
        check("//p[last()]",
              XPathEngine.evaluate("//p[last()]", in: document.root).first?.textContent ?? "",
              "第二段")
        check("//p[2]",
              XPathEngine.evaluate("//p[2]", in: document.root).first?.textContent ?? "",
              "第二段")
        check("规则引擎走 XPath：//a/@href",
              LegadoRuleEngine.values("//a/@href", in: document, context: context)
                .joined(separator: "|"),
              "/book/1.html|https://example.com/book/2.html")
        check("XPath + 正则：//p/text()##第##",
              LegadoRuleEngine.values("//p/text()##第", in: document, context: context)
                .joined(separator: "|"),
              "一段|二段")

        print("jsoup")
        let jsoupScript = """
        var doc = org.jsoup.Jsoup.parse(result);
        var items = doc.select('div.item');
        var first = doc.selectFirst('a');
        [items.size(),
         items.get(1).selectFirst('span.name').text(),
         first.attr('href'),
         first.hasAttr('title'),
         doc.select('#content').attr('class'),
         doc.select('p').last().text(),
         doc.selectFirst('div.item').attr('data-id')
        ].join('|')
        """
        let jsoupResult = LegadoJavaScriptEngine.shared
            .evaluate(jsoupScript, result: html, context: context).first ?? ""
        check("jsoup 链式调用", jsoupResult, "2|条目二|/book/1.html|true|box main|第二段|42")

        let jsoupText = """
        var doc = org.jsoup.Jsoup.parse(result);
        doc.select('div.special span').text()
        """
        check("jsoup 后代选择器",
              LegadoJavaScriptEngine.shared.evaluate(jsoupText, result: html, context: context).first ?? "",
              "条目二")

        print("选择器细节")
        check("class.item.1 取第二个",
              document.select("class.item.1").first?.textContent ?? "",
              "条目二")
        check(".item.1 保留类名前缀",
              document.select(".item.1").first?.textContent ?? "",
              "条目二")
        check("&& 多选择器合并",
              "\(document.selectMerged("p.line&&a").count)",
              "4")
        check("&& 合并去重",
              "\(document.selectMerged("#content p&&p.line").count)",
              "2")

        print("规则路由")
        check("CSS 与 XPath 不混淆",
              "\(LegadoRuleEngine.values("class.item", in: document, context: context).count)",
              "2")
        check("JSONPath 过滤",
              LegadoJSONPath.stringValues("$.list[?(@.kind == 'a')].name",
                                          in: ["list": [["kind": "a", "name": "命中"], ["kind": "b", "name": "跳过"]]]
                                          ).joined(),
              "命中")

        print("书源变量")
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("booksource-vars-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let store = BookSourceVariableStore(directory: tempDir)
        store.setVariable("tk-1", key: "token", for: "https://a.com")
        store.setVariable("b-value", key: "domain", for: "https://b.com")
        check("写入后可读", store.variable("token", for: "https://a.com") ?? "", "tk-1")
        check("书源之间隔离", store.variable("token", for: "https://b.com") ?? "", "")
        check("同名键互不影响", store.variable("domain", for: "https://a.com") ?? "", "")
        store.removeVariable("token", for: "https://a.com")
        check("删除变量", store.variable("token", for: "https://a.com") ?? "", "")

        store.setVariable("persist-me", key: "token", for: "https://a.com")
        store.flush()
        let reloaded = BookSourceVariableStore(directory: tempDir)
        check("重启后仍可读（模拟）", reloaded.variable("token", for: "https://a.com") ?? "", "persist-me")
        check("敏感键识别", "\(BookSourceVariableStore.isSensitive("Cookie"))", "true")
        try? FileManager.default.removeItem(at: tempDir)

        print("JS 跨上下文变量")
        let sourceA = BookSource(id: UUID(), name: "源A", group: "", sourceURL: "https://js-a.example",
                                 type: 0, enabled: true, enabledExplore: true, exploreURL: "",
                                 searchURL: "", header: "", comment: "", weight: 0,
                                 lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
                                 rawJSON: Data("{}".utf8))
        var sourceB = sourceA
        sourceB = BookSource(id: UUID(), name: "源B", group: "", sourceURL: "https://js-b.example",
                             type: 0, enabled: true, enabledExplore: true, exploreURL: "",
                             searchURL: "", header: "", comment: "", weight: 0,
                             lastUpdateTime: 0, importedAt: Date(), collectionName: nil,
                             rawJSON: Data("{}".utf8))
        let ctxA = LegadoRuleContext(source: sourceA, baseURL: URL(string: "https://js-a.example"))
        let ctxB = LegadoRuleContext(source: sourceB, baseURL: URL(string: "https://js-b.example"))
        _ = LegadoJavaScriptEngine.shared.evaluate("java.put('token', 'from-js')", result: "", context: ctxA)
        check("新上下文读到 java.put 的值",
              LegadoJavaScriptEngine.shared.evaluate("source.getVariable('token')", result: "", context: ctxA).first ?? "",
              "from-js")
        check("另一书源读不到",
              LegadoJavaScriptEngine.shared.evaluate("source.getVariable('token')", result: "", context: ctxB).first ?? "",
              "")
        _ = LegadoJavaScriptEngine.shared.evaluate("java.remove('token')", result: "", context: ctxA)
        check("JS 删除变量",
              LegadoJavaScriptEngine.shared.evaluate("source.getVariable('token')", result: "", context: ctxA).first ?? "",
              "")

        print("请求描述")
        let objectSpec = LegadoRequestSpec.objectSpec(
            from: #"{"url":"/api/search","method":"POST","body":"kw=1","charset":"gbk"}"#)
        check("对象型 bookUrl 取地址", objectSpec?.url ?? "", "/api/search")
        check("对象型 bookUrl 取 method", objectSpec?.method ?? "", "POST")
        check("对象型 bookUrl 取 body", objectSpec?.body ?? "", "kw=1")
        check("对象型 bookUrl 取 charset", objectSpec?.charset ?? "", "gbk")
        let arraySpecs = LegadoRequestSpec.specs(fromJSONArray:
            #"["https://x/2.html", {"url":"https://x/3.html","method":"POST"}]"#)
        check("JS 数组分页条数", "\(arraySpecs.count)", "2")
        check("JS 数组分页 method", arraySpecs.last?.method ?? "", "POST")
        check("普通字符串不当对象", LegadoRequestSpec.objectSpec(from: "/book/1.html") == nil ? "nil" : "spec", "nil")

        let jsArray = LegadoJavaScriptEngine.shared.evaluate(
            "[{url:'https://x/1.html'},{url:'https://x/2.html',method:'POST'}]",
            result: "", context: context)
        check("JS 返回对象数组序列化", jsArray.joined(separator: "|"), #"{"url":"https://x/1.html"}|{"url":"https://x/2.html","method":"POST"}"#)

        print("JS 全局注入")
        var ctxWithKey = LegadoRuleContext(source: source, baseURL: URL(string: "https://example.com/"))
        ctxWithKey.variables = ["key": "斗罗", "page": "2"]
        check("key 作为全局变量可见",
              LegadoJavaScriptEngine.shared.evaluate("key + '/' + page", result: "", context: ctxWithKey).first ?? "",
              "斗罗/2")
        check("JS 里可拼出搜索地址",
              LegadoJavaScriptEngine.shared.evaluate("'/s?q=' + encodeURIComponent(key)", result: "", context: ctxWithKey).first ?? "",
              "/s?q=%E6%96%97%E7%BD%97")

        print("Cookie 挑战页")
        let challenge = """
        <html><body><script>(function(){var d=new Date();var t=(882654).toString(36)+"_"+(1583867302136).toString(36);document.cookie="__cn_v="+t+"; expires=x; path=/";if(document.cookie.indexOf("__cn_v=")!==-1){location.reload();}else{document.body.innerHTML="no";}})();</script></body></html>
        """
        check("识别挑战页", "\(BookSourceNetwork.isCookieChallenge(challenge))", "true")
        let cookies = BookSourceNetwork.solveCookieChallenge(challenge, url: URL(string: "https://ixdzs8.com/new/")!)
        check("解出 cookie 名", cookies?.keys.first ?? "", "__cn_v")
        check("cookie 值非空", (cookies?["__cn_v"]?.isEmpty == false) ? "yes" : "no", "yes")
        check("普通页面不误判", "\(BookSourceNetwork.isCookieChallenge("<html><body>正文</body></html>"))", "false")

        print("\n结果：\(passed) 通过，\(failed) 失败")
        exit(failed == 0 ? 0 : 1)
    }
}
