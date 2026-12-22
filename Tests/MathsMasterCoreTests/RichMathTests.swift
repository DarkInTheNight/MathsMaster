import Foundation
import Testing
@testable import MathsMasterCore

struct RichMathTests {

    // MARK: - MathJaxCodec (offline bundle decompression)

    @Test func decompressesRawDeflateBase64() throws {
        // Generated with Python zlib.compressobj(level=9, wbits=-15) matching tools/generate-mathjax-bundle.py
        let b64 = "K8/MS8kv1/NNLMnwSqywrS5LLSrOzM+zUjfWM9IzUtcpSa2wKikqTdUpLksHM2qtFfT1FfLT0nIy81IVkkrzUnJSFUpSi0u4AA=="
        let data = try #require(MathJaxCodec.decompress(base64RawDeflate: b64))
        #expect(String(data: data, encoding: .utf8) == "window.MathJax={version:'3.2.2',tex:true,svg:true}; // offline bundle test\n")

        // Chunked variant (how MathJaxBundle stores tex-svg-full.js)
        let mid = b64.index(b64.startIndex, offsetBy: b64.count / 2)
        let chunked = try #require(MathJaxCodec.decompress(chunks: [String(b64[..<mid]) + "\n", String(b64[mid...])]))
        #expect(chunked == data)

        // Invalid input fails cleanly
        #expect(MathJaxCodec.decompress(base64RawDeflate: "") == nil)
        #expect(MathJaxCodec.decompress(base64RawDeflate: "not-valid-deflate-data!!!") == nil)
    }

    // MARK: - v0.29 stray block HTML in AI replies

    @Test func markdownModeNeverLeaksBlockHTMLTags() {
        let input = "Intro\n<li>Method A: \\(0 < \\varepsilon < 1\\) gives 0.</li>\n<li>Method B \\[ x > 0 \\]</li>\n</ul>\nDone.</li>"
        let out = RichMathHTML.render(input, mode: .markdown)
        #expect(!out.contains("&lt;/li"))
        #expect(!out.contains("&lt;li"))
        #expect(!out.contains("&lt;/ul"))
        #expect(out.contains("<li>"))
        #expect(out.contains("0 &lt; \\varepsilon &lt; 1"))
        #expect(out.contains("x &gt; 0"))
    }

    // MARK: - Card HTML mode

    @Test func cardHTMLPreservesMathAndEscapesRawLessThanInsideMath() {
        let input = #"<b>1. Statement:</b> For \(X_1, X_2\), \(\mathbb{P}(X_1 < x) = F(x)\) and \[\begin{aligned} a &= b \\ c &< d \end{aligned}\]"#
        let out = RichMathHTML.render(input, mode: .cardHTML)
        #expect(out.contains("<b>1. Statement:</b>"))
        #expect(out.contains(#"\(X_1, X_2\)"#))
        #expect(out.contains(#"\(\mathbb{P}(X_1 &lt; x) = F(x)\)"#))
        #expect(out.contains(#"a &amp;= b \\ c &amp;&lt; d"#))
    }

    @Test func cardHTMLDoesNotDoubleEscapeExistingEntitiesInMath() {
        let input = #"Check \(a &lt; b &amp; c &gt; d\)."#
        let out = RichMathHTML.render(input, mode: .cardHTML)
        #expect(out.contains(#"\(a &lt; b &amp; c &gt; d\)"#))
        #expect(!out.contains("&amp;lt;"))
        #expect(!out.contains("&amp;amp;"))
    }

    @Test func cardHTMLUnescapesDoubleEscapedDelimitersWithoutBreakingAlign() {
        let input = #"Inline \\(\sigma_1 + \sigma_2\\) and display \\[\begin{aligned} x &= 1 \\ y &= 2 \end{aligned}\\]"#
        let out = RichMathHTML.render(input, mode: .cardHTML)
        #expect(out.contains(#"\(\sigma_1 + \sigma_2\)"#))
        #expect(out.contains(#"\[\begin{aligned} x &amp;= 1 \\ y &amp;= 2 \end{aligned}\]"#))
        #expect(!out.contains(#"\\("#))
        #expect(!out.contains(#"\\["#))
    }

    @Test func cardHTMLHandlesDollarDelimitersWithoutBreakingCurrency() {
        let input = #"Costs £5 or $5 and $10 (or $5-$10), while $\mathbb{P}(A) = 1/2$ and $$\sum_{n=1}^\infty 2^{-n} = 1$$."#
        let out = RichMathHTML.render(input, mode: .cardHTML)
        #expect(out.contains("£5"))
        #expect(out.contains("$5 and $10"))
        #expect(out.contains("$5-$10"))
        #expect(out.contains(#"\(\mathbb{P}(A) = 1/2\)"#))
        #expect(out.contains(#"\[\sum_{n=1}^\infty 2^{-n} = 1\]"#))
    }

    @Test func cardHTMLPassesSVGAroundAndStripsScripts() {
        let input = #"<b>Diagram:</b><svg viewBox="0 0 100 50"><circle cx="25" cy="25" r="20" stroke="currentColor" fill="none"/></svg><script>alert(1)</script>"#
        let out = RichMathHTML.render(input, mode: .cardHTML)
        #expect(out.contains("<svg viewBox=\"0 0 100 50\">"))
        #expect(out.contains("<circle cx=\"25\""))
        #expect(!out.contains("script"))
    }

    // MARK: - Markdown + LaTeX mode

    @Test func markdownProtectsUnderscoresAsterisksAndBackslashesInsideMath() {
        let md = """
        ### Bayes' Theorem

        For events with \\(A_1, A_2, \\dots, A_n\\) and adjoint \\(T^* + S^*\\), we write **conditional probability** as:

        \\[
        \\mathbb{P}(A_i \\mid B) = \\frac{\\mathbb{P}(B \\mid A_i)\\,\\mathbb{P}(A_i)}{\\sum_{j=1}^{n} \\mathbb{P}(B \\mid A_j)\\,\\mathbb{P}(A_j)}
        \\]

        Notice that `\\(a_1 + a_2\\)` inside inline code stays literal, and *emphasis* works outside math.
        """
        let out = RichMathHTML.render(md, mode: .markdown)
        #expect(out.contains("<h3>Bayes' Theorem</h3>"))
        #expect(out.contains("<strong>conditional probability</strong>"))
        #expect(out.contains("<em>emphasis</em>"))
        // Underscores & asterisks inside math MUST NOT become <em>!
        #expect(out.contains(#"\(A_1, A_2, \dots, A_n\)"#))
        #expect(out.contains(#"\(T^* + S^*\)"#))
        #expect(!out.contains("<em>1"))
        #expect(!out.contains("<em>j"))
        // Display block wrapped in mm-display, not trapped inside <p>
        #expect(out.contains(#"<div class="mm-display">\["#))
        #expect(out.contains(#"\sum_{j=1}^{n}"#))
        // Inline code preserved verbatim
        #expect(out.contains(#"<code>\(a_1 + a_2\)</code>"#))
    }

    @Test func markdownRendersListsBlockquotesCodeBlocksAndTables() {
        let md = """
        > Key identity: $\\mathbb{E}[X_1 + X_2] = \\mathbb{E}[X_1] + \\mathbb{E}[X_2]$

        - First item with **bold**
        - Second item with $0 < p < 1$

        1. Step one
        2. Step two

        | Distribution | Mean | Variance |
        | --- | :---: | ---: |
        | $\\text{Bin}(n, p)$ | $np$ | $np(1-p)$ |

        ```python
        # $not_math$ inside code fence
        x = a_1 + b_2
        ```
        """
        let out = RichMathHTML.render(md, mode: .markdown)
        #expect(out.contains("<blockquote>"))
        #expect(out.contains(#"\(\mathbb{E}[X_1 + X_2] = \mathbb{E}[X_1] + \mathbb{E}[X_2]\)"#))
        #expect(out.contains("<ul><li>First item with <strong>bold</strong></li><li>Second item with \\(0 &lt; p &lt; 1\\)</li></ul>"))
        #expect(out.contains("<ol><li>Step one</li><li>Step two</li></ol>"))
        #expect(out.contains("<div class=\"mm-table-wrap\"><table><thead>"))
        #expect(out.contains("text-align:center"))
        #expect(out.contains("text-align:right"))
        #expect(out.contains(#"\(\text{Bin}(n, p)\)"#))
        #expect(out.contains("<pre><code class=\"language-python\">"))
        #expect(out.contains("# $not_math$ inside code fence"))
    }

    @Test func markdownProtectsBareLatexEnvironmentsAndPreservesExistingHTML() {
        let bareEnv = """
        Here is the derivation:

        \\begin{align}
        \\mathbb{P}(A \\cup B) &= \\mathbb{P}(A) + \\mathbb{P}(B) - \\mathbb{P}(A \\cap B) \\\\
        &\\le \\mathbb{P}(A) + \\mathbb{P}(B)
        \\end{align}
        """
        let out = RichMathHTML.render(bareEnv, mode: .markdown)
        #expect(out.contains(#"<div class="mm-display">\[\begin{align}"#))
        #expect(out.contains(#"&amp;= \mathbb{P}(A)"#))
        #expect(!out.contains("<em>"))

        // Existing HTML from AttemptMarking.displayHTML passes through cleanly
        let htmlMarking = "<p>Fine.</p>\n<ul><li><i>x=1</i><br>sign<br><b>Fix:</b> \\(x=-1\\)</li></ul>"
        let outMarking = RichMathHTML.render(htmlMarking, mode: .markdown)
        #expect(outMarking.contains("<p>Fine.</p>"))
        #expect(outMarking.contains("<ul><li><i>x=1</i>"))
        #expect(outMarking.contains(#"\(x=-1\)"#))
    }

    @Test func markdownDoesNotItalicizeMidWordUnderscores() {
        let md = "Use `cards_media` or foo_bar_baz and _real italic_."
        let out = RichMathHTML.render(md, mode: .markdown)
        #expect(out.contains("foo_bar_baz"))
        #expect(out.contains("<em>real italic</em>"))
    }

    // MARK: - Document template & detection

    @Test func documentTemplateIsFullyOfflineAndAutoSizing() {
        let html = RichMathHTML.documentHTML(style: .chat, autoHeight: true)
        #expect(html.contains("mm://app/mathjax.js"))
        #expect(!html.contains("http://"))
        #expect(!html.contains("https://"))
        #expect(!html.contains("cdn.jsdelivr"))
        #expect(!html.contains("cdnjs"))
        #expect(html.contains("ResizeObserver"))
        #expect(html.contains("overflow-x: auto"))
        #expect(html.contains("-apple-system"))
        #expect(html.contains("prefers-color-scheme: dark"))
    }

    @Test func detectsRichContentAccurately() {
        #expect(RichMathHTML.containsRichContent(#"Why does \(\chi_A(A)=0\) hold?"#))
        #expect(RichMathHTML.containsRichContent("Look at $x^2 + y^2 = 1$"))
        #expect(RichMathHTML.containsRichContent("Use **bold** here"))
        #expect(RichMathHTML.containsRichContent("- bullet item"))
        #expect(!RichMathHTML.containsRichContent("Why is this true?"))
        #expect(!RichMathHTML.containsRichContent("It costs £5 or $5 and $10."))
    }

    // MARK: - Plain text preview (list rows, zero ugly backslashes)

    @Test func plainPreviewConvertsLatexToReadableUnicode() {
        let front = #"<b>Inclusion–Exclusion:</b> Show \(\mathbb{P}(A \cup B) = \sum_{i=1}^{\infty} \frac{1}{2^i}\) with \(\alpha \le \beta\)"#
        let preview = CardText.plainPreview(front)
        #expect(preview.contains("ℙ(A ∪ B)"))
        #expect(preview.contains("∑"))
        #expect(preview.contains("∞"))
        #expect(preview.contains("1/2"))
        #expect(preview.contains("α ≤ β"))
        #expect(!preview.contains("\\"))

        let svgFront = #"Sketch <svg viewBox="0 0 10 10"><circle r="4"/></svg> of Cayley\(-\)Hamilton"#
        let svgPreview = CardText.plainPreview(svgFront)
        #expect(svgPreview.contains("[diagram]"))
        #expect(!svgPreview.contains("\\("))

        // Section chip titles strip LaTeX delimiters cleanly (no raw \(n = 2\) in chips)
        let sections = CardText.sections(in: #"<b>1. Statement:</b> x <b>2. Venn Diagram (\(n = 2\)):</b> y"#)
        #expect(sections == ["Statement", "Venn Diagram (n = 2)"])
    }

    // MARK: - Regression: IMG_4209 (math vanished when the reply also contained inline <b>/<i>/<br> tags)

    @Test func inlineHTMLTagsNeverSwallowMathPlaceholders() {
        let input = #"Here is the trap: the kernel is <i>not</i> integrable uniformly in \([-\pi,\pi]\) &mdash; in fact, \(\int|D_N|\to\infty\). The <b>only</b> reason is cancellation between lobes of \(D_N\).<br>If <b>\(f\)</b> has infinitely many extrema near \(\theta_0\), then \(f(\theta_0+u)\) can flip."#
        let html = RichMathHTML.render(input, mode: .markdown)
        for body in [#"[-\pi,\pi]"#, #"\int|D_N|\to\infty"#, #"D_N"#, #"f"#, #"\theta_0"#, #"f(\theta_0+u)"#] {
            #expect(html.contains("\\(\(body)\\)"), "missing math: \(body)")
        }
        #expect(!html.contains("\u{E000}"))
        #expect(html.contains("<i>not</i>"))
    }
}
