# spec-external-ok: 纯 MIME 解析与正文渲染用例，合成样本，不访问外部网络/真实邮箱
require "spec"
require "base64"
require "../../src/channels/email/mime"

private def mime_mail(headers : String, body : String | Bytes) : String
  io = IO::Memory.new
  io << headers
  io << "\r\n\r\n"
  case body
  when String then io << body
  when Bytes  then io.write(body)
  end
  String.new(io.to_slice)
end

private def mime_text_mail(headers : String, body : String) : String
  mime_mail(headers, body)
end

private def mime_bytes_mail(headers : String, body : Bytes) : String
  mime_mail(headers, body)
end

private def mime_parse(raw : String) : Sebas::Channels::Email::Mime::ParsedMail
  Sebas::Channels::Email::Mime.parse(raw)
end

private def mime_render(raw : String) : String
  Sebas::Channels::Email::Mime.render_body(mime_parse(raw))
end

private def mime_attachment_line(content : String, index : Int32) : String?
  prefix = "#{index}. "
  content.split('\n').find(&.starts_with?(prefix))
end

module Sebas
  describe "email MIME 解析与正文渲染（M12.3-WP1 #1038，契约 email-inbound-normalization.md §5.2/§8 E1–E6）" do
    it "E1 base64 alternative：解码 text/plain、头名大小写不敏感、嵌套头/HTML/boundary 不进正文" do
      raw = mime_text_mail(
        "From: =?UTF-8?Q?Alice_=E5=BC=A0?= <alice@example.com>\r\n" \
        "To: me@example.com\r\n" \
        "Subject: =?UTF-8?B?5Lya6K6u6YCa55+l?=\r\n" \
        "Date: Mon, 22 Dec 2025 10:00:00 +0800\r\n" \
        "Message-ID: <msg-1@example.com>\r\n" \
        "In-Reply-To: <root@example.com>\r\n" \
        "References: <root@example.com> <prev@example.com>\r\n" \
        "MIME-Version: 1.0\r\n" \
        "CONTENT-TYPE: MULTIPART/ALTERNATIVE; BOUNDARY=\"b1\"",
        "preamble\r\n" \
        "--b1\r\n" \
        "Content-Type: text/plain; CHARSET=UTF-8\r\n" \
        "Content-Transfer-Encoding: BASE64\r\n" \
        "\r\n" \
        "5L2g5aW977yM5rWL6K+V\r\n" \
        "--b1\r\n" \
        "Content-Type: text/html; charset=utf-8\r\n" \
        "Content-Transfer-Encoding: base64\r\n" \
        "\r\n" \
        "PHA+5L2g5aW9PC9wPg==\r\n" \
        "--b1--\r\n")
      parsed = mime_parse(raw)
      parsed.from.should eq("alice@example.com")
      parsed.from_display.should eq("Alice 张")
      parsed.subject.should eq("会议通知")
      parsed.date.should eq("Mon, 22 Dec 2025 10:00:00 +0800")
      parsed.message_id.should eq("<msg-1@example.com>")
      parsed.in_reply_to.should eq("<root@example.com>")
      parsed.references.should eq("<root@example.com> <prev@example.com>")
      parsed.text.should eq("你好，测试")
      parsed.html.should eq("")
      parsed.attachments.should be_empty
      parsed.warnings.should be_empty

      rendered = Channels::Email::Mime.render_body(parsed)
      rendered.should eq("你好，测试")
      rendered.valid_encoding?.should be_true
      rendered.should_not contain("5L2g5aW977yM5rWL6K+V")
      rendered.should_not contain("<p>")
      rendered.should_not contain("--b1")
      rendered.should_not contain("Content-Type")
    end

    it "E1 嵌套 mixed(alternative(QP) + 图片附件)：正文取内层 text/plain，其余叶子进附件元数据" do
      raw = mime_text_mail(
        "From: Bob <bob@example.com>\r\n" \
        "Subject: Mixed nested\r\n" \
        "MIME-Version: 1.0\r\n" \
        "Content-Type: multipart/mixed; boundary=\"outer\"",
        "--outer\r\n" \
        "Content-Type: multipart/alternative; boundary=inner\r\n" \
        "\r\n" \
        "--inner\r\n" \
        "Content-Type: text/plain; charset=utf-8\r\n" \
        "Content-Transfer-Encoding: quoted-printable\r\n" \
        "\r\n" \
        "=E4=BD=A0=E5=A5=BD=EF=BC=8C=E6=B5=8B=E8=AF=95\r\n" \
        "--inner\r\n" \
        "Content-Type: text/html; charset=utf-8\r\n" \
        "\r\n" \
        "<html><body><p>HTML fallback</p></body></html>\r\n" \
        "--inner--\r\n" \
        "--outer\r\n" \
        "Content-Type: image/png; name=\"photo.png\"\r\n" \
        "Content-Transfer-Encoding: base64\r\n" \
        "Content-Disposition: attachment; filename=\"=?UTF-8?B?54Wn54mHLnBuZw==?=\"\r\n" \
        "\r\n" \
        "iVBORw0KGgo=\r\n" \
        "--outer\r\n" \
        "Content-Type: text/plain; charset=utf-8\r\n" \
        "Content-Transfer-Encoding: base64\r\n" \
        "\r\n" \
        "%%%notbase64\r\n" \
        "--outer--\r\n")
      parsed = mime_parse(raw)
      parsed.from.should eq("bob@example.com")
      parsed.from_display.should eq("Bob")
      parsed.subject.should eq("Mixed nested")
      parsed.text.should eq("你好，测试")
      parsed.attachments.size.should eq(2)
      image = parsed.attachments.first
      image.filename.should eq("照片.png")
      image.content_type.should eq("image/png")
      image.size.should eq(8)
      image.disposition.should eq("attachment")
      image.mime_type.should eq("image/png")
      image.bytes.should eq(8)
      image.inline?.should be_false
      parsed.warnings.any?(&.includes?("invalid base64 data")).should be_true

      rendered = Channels::Email::Mime.render_body(parsed)
      rendered.should contain("你好，测试")
      rendered.should contain("1. 照片.png (image/png, 8 bytes, attachment)")
      rendered.should_not contain("iVBORw0KGgo=")
      rendered.should_not contain("--outer")
      rendered.should_not contain("HTML fallback")
      rendered.should_not contain("notbase64")
      rendered.valid_encoding?.should be_true
    end

    it "E1 related(html + inline image) 与单部件 HTML：HTML 只经 Extractor，提取为空不回退原始 HTML" do
      related = mime_text_mail(
        "From: Carol <carol@example.com>\r\n" \
        "Subject: Related\r\n" \
        "MIME-Version: 1.0\r\n" \
        "Content-Type: multipart/related; boundary=\"rel\"",
        "--rel\r\n" \
        "Content-Type: text/html; charset=utf-8\r\n" \
        "\r\n" \
        "<html><body><p>Hello related</p></body></html>\r\n" \
        "--rel\r\n" \
        "Content-Type: image/png\r\n" \
        "Content-Transfer-Encoding: base64\r\n" \
        "Content-Disposition: inline; filename=\"logo.png\"\r\n" \
        "\r\n" \
        "iVBORw0KGgo=\r\n" \
        "--rel--\r\n")
      parsed = mime_parse(related)
      parsed.text.should eq("Hello related")
      parsed.html.should contain("<p>Hello related</p>")
      parsed.attachments.size.should eq(1)
      parsed.attachments.first.filename.should eq("logo.png")
      parsed.attachments.first.disposition.should eq("inline")
      parsed.attachments.first.inline?.should be_true
      rendered = Channels::Email::Mime.render_body(parsed)
      rendered.should contain("Hello related")
      rendered.should contain("1. logo.png (image/png, 8 bytes, inline)")
      rendered.should_not contain("<p>")
      rendered.should_not contain("iVBORw0KGgo=")
      rendered.should_not contain("--rel")

      single = mime_text_mail(
        "From: dave@example.com\r\nSubject: Single HTML\r\nContent-Type: text/html; charset=utf-8",
        "<html><body><p>Only HTML</p></body></html>")
      parsed_single = mime_parse(single)
      parsed_single.text.should eq("Only HTML")
      parsed_single.html.should contain("<p>Only HTML</p>")
      Channels::Email::Mime.render_body(parsed_single).should eq("Only HTML")

      empty = mime_text_mail(
        "From: dave@example.com\r\nSubject: Empty HTML\r\nContent-Type: text/html; charset=utf-8",
        "<html><body><script>var hidden = 1;</script></body></html>")
      parsed_empty = mime_parse(empty)
      parsed_empty.text.should eq("")
      parsed_empty.html.should contain("<script>")
      rendered_empty = Channels::Email::Mime.render_body(parsed_empty)
      rendered_empty.should eq("[email body empty]")
      rendered_empty.should_not contain("<html>")
      rendered_empty.should_not contain("<script>")
      rendered_empty.should_not contain("hidden")
    end

    it "E2 部件级 CTE：7bit/8bit/binary/base64 空白缺 padding/QP 中文与软换行容错" do
      cases = [
        {"7bit", "Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: 7bit", "plain 7bit", "plain 7bit"},
        {"binary", "Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: binary", "binary text", "binary text"},
        {"base64 whitespace", "Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64", "SGVs bG8=\r\n", "Hello"},
        {"base64 no padding", "Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64", "SGVsbG8", "Hello"},
        {"qp utf8", "Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: quoted-printable", "=E4=BD=A0=E5=A5=BD=\r\n=EF=BC=8C=E6=B5=8B=E8=AF=95", "你好，测试"},
      ]
      cases.each do |(_label, headers, body, expected)|
        parsed = mime_parse(mime_text_mail("From: a@example.com\r\nSubject: t\r\n#{headers}", body))
        parsed.text.should eq(expected)
        parsed.warnings.should be_empty
        Channels::Email::Mime.render_body(parsed).should eq(expected)
      end

      latin1 = mime_bytes_mail(
        "From: a@example.com\r\nSubject: latin\r\nContent-Type: text/plain; charset=iso-8859-1",
        Bytes[0x63_u8, 0x61_u8, 0x66_u8, 0xE9_u8])
      mime_parse(latin1).text.should eq("café")
      cp1252 = mime_bytes_mail(
        "From: a@example.com\r\nSubject: cp1252\r\nContent-Type: text/plain; charset=windows-1252",
        Bytes[0x80_u8, 0x93_u8, 0xE9_u8])
      mime_parse(cp1252).text.should eq("€“é")
    end

    it "E3 charset：GB2312/GBK/GB18030、Big5、Shift_JIS 解为可读文本；未知/非法字节 scrub + 首行稳定标记" do
      gb_bytes = Bytes[0xC4_u8, 0xE3_u8, 0xBA_u8, 0xC3_u8]
      %w[gb2312 GBK gb18030].each do |label|
        raw = mime_bytes_mail(
          "From: a@example.com\r\nSubject: gb\r\nContent-Type: text/plain; charset=#{label}",
          gb_bytes)
        parsed = mime_parse(raw)
        parsed.text.should eq("你好")
        parsed.text.valid_encoding?.should be_true
        parsed.warnings.should be_empty
      end

      big5 = mime_bytes_mail(
        "From: a@example.com\r\nSubject: big5\r\nContent-Type: text/plain; charset=big5",
        Bytes[0xA7_u8, 0x41_u8, 0xA6_u8, 0x6E_u8])
      mime_parse(big5).text.should eq("你好")

      sjis = mime_bytes_mail(
        "From: a@example.com\r\nSubject: sjis\r\nContent-Type: text/plain; charset=shift_jis",
        Bytes[0x93_u8, 0xFA_u8, 0x96_u8, 0x7B_u8, 0x8C_u8, 0xEA_u8])
      mime_parse(sjis).text.should eq("日本語")

      gbk_base64 = mime_text_mail(
        "From: a@example.com\r\nSubject: gbk-b64\r\nContent-Type: text/plain; charset=gbk\r\nContent-Transfer-Encoding: base64",
        Base64.strict_encode(gb_bytes))
      mime_parse(gbk_base64).text.should eq("你好")

      unknown = mime_text_mail(
        "From: a@example.com\r\nSubject: unknown\r\nContent-Type: text/plain; charset=\"X-Unknown\"",
        "Hello unknown")
      parsed_unknown = mime_parse(unknown)
      parsed_unknown.text.should start_with("[mail charset unsupported: x-unknown; body scrubbed]\n")
      parsed_unknown.text.should contain("Hello unknown")
      parsed_unknown.text.valid_encoding?.should be_true
      parsed_unknown.warnings.should contain("[mail charset unsupported: x-unknown; body scrubbed]")

      bad_utf8 = mime_bytes_mail(
        "From: a@example.com\r\nSubject: bad-utf8\r\nContent-Type: text/plain; charset=utf-8",
        Bytes[0xE4_u8, 0xBD_u8, 0xA0_u8, 0xFF_u8, 0xE5_u8, 0xA5_u8, 0xBD_u8])
      parsed_bad = mime_parse(bad_utf8)
      parsed_bad.text.should start_with("[mail charset utf-8: invalid bytes replaced]\n")
      parsed_bad.text.should contain('\uFFFD')
      parsed_bad.text.should contain("你")
      parsed_bad.text.should contain("好")
      parsed_bad.text.valid_encoding?.should be_true
      parsed_bad.warnings.should contain("[mail charset utf-8: invalid bytes replaced]")

      bad_gbk = mime_bytes_mail(
        "From: a@example.com\r\nSubject: bad-gbk\r\nContent-Type: text/plain; charset=gbk",
        Bytes[0xC4_u8, 0xE3_u8, 0xFF_u8, 0xBA_u8, 0xC3_u8])
      parsed_gbk = mime_parse(bad_gbk)
      parsed_gbk.text.should start_with("[mail charset gbk: invalid bytes replaced]\n")
      parsed_gbk.text.should contain('\uFFFD')
      parsed_gbk.text.should contain("你")
      parsed_gbk.text.should contain("好")
      parsed_gbk.text.valid_encoding?.should be_true

      bad_ascii = mime_bytes_mail(
        "From: a@example.com\r\nSubject: bad-ascii\r\nContent-Type: text/plain; charset=us-ascii",
        Bytes[0x41_u8, 0x80_u8, 0x42_u8])
      parsed_ascii = mime_parse(bad_ascii)
      parsed_ascii.text.should start_with("[mail charset us-ascii: invalid bytes replaced]\n")
      parsed_ascii.text.should contain("A")
      parsed_ascii.text.should contain("B")
      parsed_ascii.text.should contain('\uFFFD')
      parsed_ascii.text.valid_encoding?.should be_true
    end

    it "E4 RFC 2047 主题与显示名：相邻编码词合并、坏词原样保留、头字段不进正文" do
      raw = mime_text_mail(
        "From: =?UTF-8?Q?Alice_=E5=BC=A0?= <alice@example.com>\r\n" \
        "Subject: =?UTF-8?B?5Lya6K6u?= =?UTF-8?B?6YCa55+l?= =?UTF-8?B?%%%?=\r\n" \
        "Message-ID: <m2@example.com>\r\n" \
        "In-Reply-To: <m1@example.com>\r\n" \
        "References: <m0@example.com> <m1@example.com>\r\n" \
        "Content-Type: text/plain; charset=utf-8",
        "body only")
      parsed = mime_parse(raw)
      parsed.from.should eq("alice@example.com")
      parsed.from_display.should eq("Alice 张")
      parsed.subject.should eq("会议通知 =?UTF-8?B?%%%?=")
      parsed.message_id.should eq("<m2@example.com>")
      parsed.in_reply_to.should eq("<m1@example.com>")
      parsed.references.should eq("<m0@example.com> <m1@example.com>")
      parsed.text.should eq("body only")
      rendered = Channels::Email::Mime.render_body(parsed)
      rendered.should eq("body only")
      rendered.should_not contain("alice@example.com")
      rendered.should_not contain("会议通知")
      rendered.should_not contain("Message-ID")
      rendered.should_not contain("<m2@example.com>")

      no_display = mime_text_mail("From: plain@example.com\r\nSubject: plain", "plain body")
      parsed_plain = mime_parse(no_display)
      parsed_plain.from.should eq("plain@example.com")
      parsed_plain.from_display.should be_nil
      parsed_plain.subject.should eq("plain")

      unknown_word = mime_text_mail(
        "From: a@example.com\r\nSubject: =?X-NOPE?Q?abc?= ok",
        "x")
      mime_parse(unknown_word).subject.should eq("=?X-NOPE?Q?abc?= ok")
    end

    it "E5 渲染上限：text ≤16 KiB 按 UTF-8 边界截断、附件 ≤64 项与总数、总内容 ≤24 KiB" do
      long_text = "中" * 6000
      parsed = mime_parse(mime_text_mail(
        "From: a@example.com\r\nSubject: long\r\nContent-Type: text/plain; charset=utf-8",
        long_text))
      parsed.text.should eq(long_text)
      rendered = Channels::Email::Mime.render_body(parsed)
      rendered.bytesize.should be <= 16 * 1024
      rendered.should contain("[body truncated:")
      rendered.should contain("bytes omitted]")
      rendered.valid_encoding?.should be_true
      rendered.should start_with("中")

      parts = String.build do |io|
        io << "From: a@example.com\r\nSubject: many\r\nMIME-Version: 1.0\r\n"
        io << "Content-Type: multipart/mixed; boundary=\"att\"\r\n\r\n"
        io << "--att\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nbody\r\n"
        70.times do |i|
          io << "--att\r\nContent-Type: application/octet-stream\r\n"
          io << "Content-Disposition: attachment; filename=\"file-#{i}.bin\"\r\n"
          io << "Content-Transfer-Encoding: base64\r\n\r\nQUJD\r\n"
        end
        io << "--att--\r\n"
      end
      parsed_many = mime_parse(parts)
      parsed_many.attachments.size.should eq(70)
      rendered_many = Channels::Email::Mime.render_body(parsed_many)
      rendered_many.bytesize.should be <= 24 * 1024
      rendered_many.should contain("1. file-0.bin (application/octet-stream, 3 bytes, attachment)")
      rendered_many.should contain("64. file-63.bin (application/octet-stream, 3 bytes, attachment)")
      rendered_many.should contain("[more attachments: 6]")
      rendered_many.should_not contain("65. file-64.bin")
      rendered_many.valid_encoding?.should be_true
      mime_attachment_line(rendered_many, 64).should_not be_nil

      empty = mime_text_mail("From: a@example.com\r\nSubject: empty\r\nContent-Type: text/plain", "")
      Channels::Email::Mime.render_body(mime_parse(empty)).should eq("[email body empty]")

      only_att = mime_text_mail(
        "From: a@example.com\r\nSubject: only-att\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=\"a\"",
        "--a\r\nContent-Type: application/octet-stream\r\nContent-Disposition: attachment; filename=\"x.bin\"\r\n\r\nxyz\r\n--a--\r\n")
      rendered_att = Channels::Email::Mime.render_body(mime_parse(only_att))
      rendered_att.should eq("1. x.bin (application/octet-stream, 3 bytes, attachment)")
      rendered_att.should_not contain("[email body empty]")

      long_names = String.build do |io|
        io << "From: a@example.com\r\nSubject: names\r\nMIME-Version: 1.0\r\n"
        io << "Content-Type: multipart/mixed; boundary=\"n\"\r\n\r\n"
        io << "--n\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n#{"中" * 6000}\r\n"
        70.times do |i|
          io << "--n\r\nContent-Type: application/octet-stream\r\n"
          io << "Content-Disposition: attachment; filename=\"#{"长" * 60}-#{i}.bin\"\r\n\r\nx\r\n"
        end
        io << "--n--\r\n"
      end
      rendered_long = Channels::Email::Mime.render_body(mime_parse(long_names))
      rendered_long.bytesize.should be <= 24 * 1024
      rendered_long.valid_encoding?.should be_true
      rendered_long.should contain("[body truncated:")
    end

    it "E6 >32KB 内嵌图：不丢信、正文解码可读、附件只列元数据且总内容有界" do
      image = Bytes.new(40 * 1024) { |i| (i % 251).to_u8 }
      raw = mime_text_mail(
        "From: sender@example.com\r\n" \
        "Subject: Big image\r\n" \
        "MIME-Version: 1.0\r\n" \
        "Content-Type: multipart/related; boundary=\"big\"",
        "--big\r\n" \
        "Content-Type: text/html; charset=utf-8\r\n" \
        "\r\n" \
        "<html><body><p>Big image body</p></body></html>\r\n" \
        "--big\r\n" \
        "Content-Type: image/png\r\n" \
        "Content-Transfer-Encoding: base64\r\n" \
        "Content-Disposition: inline; filename=\"big.png\"\r\n" \
        "\r\n" \
        "#{Base64.strict_encode(image)}\r\n" \
        "--big--\r\n")
      parsed = mime_parse(raw)
      parsed.text.should eq("Big image body")
      parsed.attachments.size.should eq(1)
      parsed.attachments.first.size.should eq(40 * 1024)
      parsed.attachments.first.disposition.should eq("inline")
      rendered = Channels::Email::Mime.render_body(parsed)
      rendered.should eq("Big image body\n\n1. big.png (image/png, 40960 bytes, inline)")
      rendered.bytesize.should be <= 24 * 1024
      rendered.valid_encoding?.should be_true
      rendered.should_not contain("iVBOR")
    end

    it "坏 MIME 与非法输入：缺 boundary/无 boundary/缺闭合/超深/超多部件/坏 base64/坏头/空输入均不抛出" do
      missing = mime_text_mail(
        "From: a@example.com\r\nSubject: missing boundary\r\nContent-Type: multipart/mixed",
        "raw body")
      parsed_missing = mime_parse(missing)
      parsed_missing.warnings.should contain("multipart missing boundary")
      Channels::Email::Mime.render_body(parsed_missing).should eq("[email body empty]")

      not_found = mime_text_mail(
        "From: a@example.com\r\nSubject: no boundary line\r\nContent-Type: multipart/mixed; boundary=zz",
        "just text")
      parsed_not_found = mime_parse(not_found)
      parsed_not_found.warnings.should contain("multipart boundary not found")
      Channels::Email::Mime.render_body(parsed_not_found).should eq("[email body empty]")

      unclosed = mime_text_mail(
        "From: a@example.com\r\nSubject: unclosed\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=u",
        "--u\r\nContent-Type: text/plain; charset=utf-8\r\n\r\nstill readable\r\n")
      parsed_unclosed = mime_parse(unclosed)
      parsed_unclosed.text.should eq("still readable")
      parsed_unclosed.warnings.should contain("multipart missing closing boundary")

      deep_headers = "From: a@example.com\r\nSubject: deep\r\nMIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=\"d0\""
      deep_body = String.build do |io|
        20.times do |i|
          io << "--d#{i}\r\nContent-Type: multipart/mixed; boundary=\"d#{i + 1}\"\r\n\r\n"
        end
        io << "leaf"
      end
      parsed_deep = mime_parse(mime_text_mail(deep_headers, deep_body))
      parsed_deep.warnings.should contain("multipart depth limit exceeded")
      Channels::Email::Mime.render_body(parsed_deep).valid_encoding?.should be_true

      many = String.build do |io|
        io << "From: a@example.com\r\nSubject: many\r\nMIME-Version: 1.0\r\n"
        io << "Content-Type: multipart/mixed; boundary=\"p\"\r\n\r\n"
        300.times do |i|
          io << "--p\r\nContent-Type: text/plain; charset=utf-8\r\n\r\npart #{i}\r\n"
        end
        io << "--p--\r\n"
      end
      parsed_many = mime_parse(many)
      parsed_many.warnings.should contain("multipart part limit exceeded")
      Channels::Email::Mime.render_body(parsed_many).bytesize.should be <= 24 * 1024

      malformed = mime_text_mail(
        "From: a@example.com\r\nSubject: bad\r\nBroken-Header-Without-Colon\r\n" \
        "Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64",
        "SGVsbG8")
      parsed_malformed = mime_parse(malformed)
      parsed_malformed.text.should eq("Hello")
      parsed_malformed.warnings.should contain("malformed header line ignored")

      bad_cte = mime_text_mail(
        "From: a@example.com\r\nSubject: cte\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: x-weird",
        "raw body")
      parsed_cte = mime_parse(bad_cte)
      parsed_cte.text.should eq("raw body")
      parsed_cte.warnings.any?(&.includes?("unknown content-transfer-encoding")).should be_true

      bad_b64 = mime_text_mail(
        "From: a@example.com\r\nSubject: b64\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64",
        "SGVsbG8=!!!")
      parsed_b64 = mime_parse(bad_b64)
      parsed_b64.text.should eq("Hello")
      parsed_b64.warnings.should contain("invalid base64 data")

      bad_qp = mime_text_mail(
        "From: a@example.com\r\nSubject: qp\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: quoted-printable",
        "ok=ZZ")
      parsed_qp = mime_parse(bad_qp)
      parsed_qp.text.should eq("ok=ZZ")
      parsed_qp.warnings.should contain("invalid quoted-printable data")

      empty = mime_parse("")
      empty.from.should eq("")
      empty.subject.should eq("")
      Channels::Email::Mime.render_body(empty).should eq("[email body empty]")

      garbage = String.new(Bytes[0x00_u8, 0xFF_u8, 0xFE_u8, 0x80_u8, 0x41_u8])
      parsed_garbage = mime_parse(garbage)
      parsed_garbage.text.valid_encoding?.should be_true
      Channels::Email::Mime.render_body(parsed_garbage).valid_encoding?.should be_true
    end
  end
end
