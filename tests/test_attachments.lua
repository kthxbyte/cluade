package.path = "./?.lua;./?/init.lua;" .. package.path
local A = require("attachments")

local fail = 0
local function ok(cond, msg)
  if cond then print("  ok  - " .. msg) else print("  FAIL- " .. msg); fail = fail + 1 end
end

local tmp = os.tmpname(); os.remove(tmp); os.execute("mkdir -p '" .. tmp .. "'")
local function write(name, data)
  local path = tmp .. "/" .. name
  local f = assert(io.open(path, "wb")); f:write(data); f:close()
  return path
end

local paths, rest = A.parse_prefix('@"my file.txt" @other.png explain this')
ok(#paths == 2 and paths[1] == "my file.txt" and paths[2] == "other.png",
  "quoted and bare leading attachments parse")
ok(rest == "explain this", "question text remains")
local qpaths, qrest = A.parse_prefix('@"say \\"hi\\".txt" remaining')
ok(#qpaths == 1 and qpaths[1] == 'say "hi".txt' and qrest == "remaining",
  "escaped quotes inside a quoted attachment path parse")
local p0, r0 = A.parse_prefix("what about @file later")
ok(#p0 == 0 and r0 == "what about @file later", "non-leading @ stays in question")

ok(A._base64_encode("Man") == "TWFu", "base64 known vector")
ok(A._base64_encode("Ma") == "TWE=", "base64 one padding")
ok(A._base64_encode("M") == "TQ==", "base64 two padding")

local cwd_abs = A._canonical(".")
local rel_note = A.resolve_path("note.txt", ".")
ok(rel_note == cwd_abs .. "/note.txt",
  "resolve_path absolutizes a relative cwd before joining")

local txt = write("note.txt", "hello document")
local text_att = assert(A._load_one(txt, tmp))
ok(text_att.kind == "document" and text_att.parts[1].type == "text",
  "text file becomes a text part")
local txt_mtime, txt_size = A._stat(txt)
ok(text_att.size == txt_size and text_att.mtime == txt_mtime,
  "document attachment carries file size and mtime")
ok(text_att.parts[1].text:find("[attached document: note.txt]\nhello document", 1, true),
  "text body carries document marker")

local png = write("dot.png", string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "abc")
local img = assert(A._load_one(png, tmp))
ok(img.kind == "image" and img.mime == "image/png", "PNG signature detected")
ok(img.parts[1].type == "image_url"
  and img.parts[1].image_url.url:find("^data:image/png;base64,", 1) ~= nil,
  "image becomes a data URL part")
ok(type(img.parts[1].cluade_attachment) == "table"
  and img.parts[1].cluade_attachment.path == png, "image part carries metadata")

local bad, berr = A._load_one(write("bin.dat", "abc\0def"), tmp)
ok(bad == nil and tostring(berr):find("unsupported binary", 1, true) ~= nil,
  "NUL binary is rejected")

local pdf = write("doc.pdf", "%PDF-1.4\nfake")
local real_pdf = A._run_pdftotext
A._run_pdftotext = function(path) return "pdf words " .. path:match("doc%.pdf$") end
local pdf_att, perr = A._load_one(pdf, tmp)
A._run_pdftotext = real_pdf
ok(pdf_att and pdf_att.mime == "application/pdf", "PDF loads via pdftotext seam")
ok(pdf_att and pdf_att.parts[1].text:find("pdf words doc.pdf", 1, true) ~= nil,
  "PDF text is embedded")
A._run_pdftotext = function() return nil, "PDF support requires `pdftotext`" end
local pdf_bad, pdf_err = A._load_one(pdf, tmp)
A._run_pdftotext = real_pdf
ok(pdf_bad == nil and tostring(pdf_err):find("pdftotext", 1, true) ~= nil,
  "missing PDF tool is an attachment error")
local pdf_called = false
A._run_pdftotext = function() pdf_called = true; return "should not run" end
local pdf_img, pdf_img_err = A.load_image(pdf, tmp)
A._run_pdftotext = real_pdf
ok(pdf_img == nil and not pdf_called
  and tostring(pdf_img_err):find("not an image", 1, true) ~= nil,
  "load_image sniffs magic bytes and never runs pdftotext on a PDF")
A._run_pdftotext = function() return string.char(255, 254) .. "bad" end
local pbad_utf8, pbad_utf8_err = A._load_one(pdf, tmp)
A._run_pdftotext = real_pdf
ok(pbad_utf8 == nil and tostring(pbad_utf8_err):find("UTF-8", 1, true) ~= nil,
  "invalid UTF-8 PDF output is rejected")

local bad_utf8 = write("badutf8.txt", "ok " .. string.char(255, 254))
local bu, bu_err = A._load_one(bad_utf8, tmp)
ok(bu == nil and tostring(bu_err):find("not valid UTF-8", 1, true) ~= nil,
  "invalid UTF-8 text is rejected")

local big = write("big.txt", string.rep("a", 40005))
local big_att = assert(A._load_one(big, tmp))
ok(big_att.parts[1].text:find("truncated at 40000 characters", 1, true) ~= nil,
  "documents truncate at 40000 characters")

local img_path = write("tiny.png", string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "x")
local prep_bad, err = A.prepare_input("@tiny.png describe", tmp, false)
ok(prep_bad == nil and tostring(err):find("vision = true", 1, true) ~= nil,
  "image attachment requires vision")
local prep = assert(A.prepare_input("@tiny.png", tmp, true))
ok(#prep.attachment_parts == 1 and prep.question == "Describe the attached image.",
  "default question for an image")
local prep_doc = assert(A.prepare_input("@note.txt summarize", tmp, false))
ok(prep_doc.question == "summarize" and #prep_doc.attachment_parts == 1,
  "documents work without vision")
ok(A.default_question({ img, img }) == "Describe the attached images.",
  "default question uses plural for images")
local second_doc = assert(A._load_one(write("second.txt", "second"), tmp))
ok(A.default_question({ text_att, second_doc }) == "Summarize the attached documents.",
  "default question uses plural for documents")
ok(A.default_question({ img, text_att }) == "Describe the attached files.",
  "default question handles mixed image and document attachments")

local notimg, nerr = A.load_image(txt, tmp)
ok(notimg == nil and tostring(nerr):find("not an image", 1, true) ~= nil,
  "load_image rejects non-images")
local bin_path = write("blob.dat", "abc\0def")
local bin_img, bin_img_err = A.load_image(bin_path, tmp)
ok(bin_img == nil and tostring(bin_img_err):find("not an image", 1, true) ~= nil,
  "load_image reports binary non-images as not an image")
local missing_img, missing_img_err = A.load_image(tmp .. "/missing.png", tmp)
ok(missing_img == nil and tostring(missing_img_err):find("no such file", 1, true) ~= nil,
  "load_image still reports missing files")
local old_max_image = A.MAX_IMAGE_BYTES
A.MAX_IMAGE_BYTES = 8
local over_img, over_err = A._load_one(png, tmp)
A.MAX_IMAGE_BYTES = old_max_image
ok(over_img == nil and tostring(over_err):find("over the", 1, true) ~= nil
  and tostring(over_err):find("limit", 1, true) ~= nil,
  "image over the size cap is rejected")

local rel_dir = ".cluade_reltest_" .. (os.tmpname():match("([^/]+)$") or "tmp")
os.execute("mkdir -p '" .. rel_dir .. "'")
local rel_png = rel_dir .. "/rel.png"
local rpf = assert(io.open(rel_png, "wb"))
rpf:write(string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "rel"); rpf:close()
local rel_loaded, rel_load_err = A._load_one("rel.png", rel_dir)
ok(rel_loaded and rel_loaded.kind == "image"
  and rel_loaded.path == cwd_abs .. "/" .. rel_png,
  "attachment load works with a relative cwd")
os.execute("rm -rf '" .. rel_dir .. "'")

local loaded = assert(A.load({ txt }, tmp))
ok(#loaded == 1 and loaded[1].kind == "document", "load resolves relative paths")
local ref_meta = { path = png, mime = "image/png", size = img.size, mtime = img.mtime }
local url, rerr = A.hydrate_reference(ref_meta)
ok(url and url:find("^data:image/png;base64,", 1) ~= nil, "hydrate_reference rebuilds data URL")
local _, changed = A.hydrate_reference({ path = png, mime = "image/png", size = 1, mtime = img.mtime })
ok(changed == "changed", "changed size is detected")
local _, missing = A.hydrate_reference({ path = tmp .. "/nope.png", mime = "image/png" })
ok(missing == "no such file", "missing file is detected")

local multi = write("multi.txt", "FIRST\n" .. string.rep("0123456789\n", 5000))
local multi_att = assert(A._load_one(multi, tmp))
local marker = "[attached document: multi.txt]\n"
local suffix = "\n... [truncated at 40000 characters]"
local payload = multi_att.parts[1].text:sub(#marker + 1, #multi_att.parts[1].text - #suffix)
ok(payload:sub(1, 6) == "FIRST\n"
  and payload:find("\n0123456789\n0123456789\n", 1, true) ~= nil
  and payload:sub(-10) == "0123456789"
  and multi_att.parts[1].text:find(suffix, 1, true) ~= nil,
  "multi-line truncation keeps content after first line up to last newline")

local late_nul = write("late.bin", string.rep("a", 9000) .. "\0tail")
local late_att, late_err = A._load_one(late_nul, tmp)
ok(late_att == nil and tostring(late_err):find("unsupported binary", 1, true) ~= nil,
  "NUL after 8 KB is rejected as binary")

local empty = write("empty.txt", "")
local empty_att = assert(A._load_one(empty, tmp))
ok(empty_att.kind == "document"
  and empty_att.parts[1].text == "[attached document: empty.txt]\n"
  and empty_att.notice:find("0 chars", 1, true) ~= nil,
  "empty file loads as empty text document")

os.execute("rm -rf '" .. tmp .. "'")
if fail == 0 then print("\nALL PASS") else print("\n" .. fail .. " FAILED"); os.exit(1) end
