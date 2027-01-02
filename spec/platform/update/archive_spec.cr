require "spec"
require "compress/gzip"
require "compress/zip"
require "file_utils"
require "../../../src/platform/update/archive"

# 流式安全解包（M13-WP2 #1142，self-update.md §6，E4）：夹具在内存里构造
# tar.gz / zip，覆盖路径穿越、绝对路径、链接条目、大小写重名、条目数与展开
# 字节限额（注入小值验证边界逻辑，避免真写 384 MiB）与截断。

WP2_ARCHIVE = ::Sebas::Platform::Update::Archive
WP2_STAGE   = ::Sebas::Platform::Update::StageCode

# ustar 头：name/size/typeflag/prefix + 校验和（夹具字段真实，便于互操作核验）。
def wp2_tar_header(name : String, size : Int64, typeflag : Char = '0', prefix : String = "") : Bytes
  h = Bytes.new(512, 0_u8)
  nb = name.to_slice
  raise "name too long" if nb.size > 100
  h[0, nb.size].copy_from(nb)
  h[100, 8].copy_from("0000644\0".to_slice)
  h[108, 8].copy_from("0000000\0".to_slice)
  h[116, 8].copy_from("0000000\0".to_slice)
  h[124, 12].copy_from(sprintf("%011o\0", size).to_slice)
  h[136, 12].copy_from("00000000000\0".to_slice)
  h[148, 8].copy_from("        ".to_slice)
  h[156] = typeflag.ord.to_u8
  h[257, 6].copy_from("ustar\0".to_slice)
  h[263, 2].copy_from("00".to_slice)
  pb = prefix.to_slice
  h[345, pb.size].copy_from(pb) unless pb.empty?
  sum = h.sum(&.to_i32)
  h[148, 8].copy_from(sprintf("%06o\0 ", sum).to_slice)
  h
end

def wp2_tar_entry(name : String, data : Bytes = Bytes.empty, typeflag : Char = '0', prefix : String = "") : Bytes
  io = IO::Memory.new
  io.write(wp2_tar_header(name, data.size.to_i64, typeflag, prefix))
  io.write(data) unless data.empty?
  pad = ((512 - (data.size % 512)) % 512)
  io.write(Bytes.new(pad, 0_u8)) if pad > 0
  io.to_slice
end

def wp2_tar_gz(entries : Array(Bytes)) : Bytes
  tar = IO::Memory.new
  entries.each { |e| tar.write(e) }
  tar.write(Bytes.new(1024, 0_u8)) # 两个零块结尾
  gz = IO::Memory.new
  Compress::Gzip::Writer.open(gz, &.write(tar.to_slice))
  gz.to_slice
end

def wp2_zip(entries : Array(Tuple(String, String))) : Bytes
  io = IO::Memory.new
  Compress::Zip::Writer.open(io) do |zip|
    entries.each do |name, body|
      name.ends_with?("/") ? zip.add_dir(name.rchop('/')) : zip.add(name, body)
    end
  end
  io.to_slice
end

def wp2_extract_dir : Path
  Path[Dir.tempdir, "sebas-archive-spec", Random::Secure.hex(6)]
end

module Sebas
  module Platform
    module Update
      describe Archive do
        it "selects format by asset name and rejects unknown names" do
          WP2_ARCHIVE.format_for("sebas-linux-x86_64.tar.gz").should eq(::Sebas::Platform::Update::Archive::Format::TarGz)
          WP2_ARCHIVE.format_for("sebas-windows-x86_64.zip").should eq(::Sebas::Platform::Update::Archive::Format::Zip)
          expect_raises(UpdateError, "unsupported_archive") do
            WP2_ARCHIVE.format_for("sebas.tar.bz2")
          end
        end

        it "extracts a well-formed tar.gz with a single package root" do
          into = wp2_extract_dir
          begin
            gz = wp2_tar_gz([
              wp2_tar_entry("pkg/", typeflag: '5'),
              wp2_tar_entry("pkg/sebas", "binary".to_slice),
              wp2_tar_entry("pkg/LICENSE", "MIT".to_slice),
            ])
            result = WP2_ARCHIVE.extract(IO::Memory.new(gz), ::Sebas::Platform::Update::Archive::Format::TarGz, into)
            result.root.should eq("pkg")
            result.files.should contain("pkg/sebas")
            File.read(into / "pkg" / "sebas").should eq("binary")
            File.read(into / "pkg" / "LICENSE").should eq("MIT")
            result.total_bytes.should eq(9_i64)
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "handles a prefix field via ustar prefix" do
          into = wp2_extract_dir
          begin
            gz = wp2_tar_gz([
              wp2_tar_entry("pkg/", typeflag: '5'),
              wp2_tar_entry("sebas", "b".to_slice, prefix: "pkg"),
            ])
            result = WP2_ARCHIVE.extract(IO::Memory.new(gz), ::Sebas::Platform::Update::Archive::Format::TarGz, into)
            result.files.should contain("pkg/sebas")
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "infers the package root without an explicit directory entry" do
          into = wp2_extract_dir
          begin
            # 部分打包工具不写目录项：只有 pkg/ 之下的文件，首段仍应判为包根。
            gz = wp2_tar_gz([wp2_tar_entry("pkg/sebas", "binary".to_slice), wp2_tar_entry("pkg/LICENSE", "MIT".to_slice)])
            result = WP2_ARCHIVE.extract(IO::Memory.new(gz), ::Sebas::Platform::Update::Archive::Format::TarGz, into)
            result.root.should eq("pkg")
            zip = wp2_zip([{"bundle/sebas.exe", "exe"}, {"bundle/sqlite3.dll", "dll"}])
            WP2_ARCHIVE.extract(IO::Memory.new(zip), ::Sebas::Platform::Update::Archive::Format::Zip, into / "z")
              .root.should eq("bundle")
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "treats a single root with a stray top-level file as flat, not single-root" do
          into = wp2_extract_dir
          begin
            gz = wp2_tar_gz([
              wp2_tar_entry("pkg/", typeflag: '5'),
              wp2_tar_entry("pkg/sebas", "b".to_slice),
              wp2_tar_entry("README", "r".to_slice),
            ])
            WP2_ARCHIVE.extract(IO::Memory.new(gz), ::Sebas::Platform::Update::Archive::Format::TarGz, into)
              .root.should be_nil
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "rejects parent-directory traversal" do
          into = wp2_extract_dir
          begin
            gz = wp2_tar_gz([wp2_tar_entry("../evil", "x".to_slice)])
            expect_raises(UpdateError, "unsafe_archive_path") do
              WP2_ARCHIVE.extract(IO::Memory.new(gz), ::Sebas::Platform::Update::Archive::Format::TarGz, into)
            end
            File.exists?(into.parent / "evil").should be_false
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "rejects absolute paths" do
          into = wp2_extract_dir
          begin
            gz = wp2_tar_gz([wp2_tar_entry("/etc/passwd", "x".to_slice)])
            expect_raises(UpdateError, "unsafe_archive_path") do
              WP2_ARCHIVE.extract(IO::Memory.new(gz), ::Sebas::Platform::Update::Archive::Format::TarGz, into)
            end
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "rejects backslash-separated names" do
          into = wp2_extract_dir
          begin
            gz = wp2_tar_gz([wp2_tar_entry("pkg\\sebas", "x".to_slice)])
            expect_raises(UpdateError, "unsafe_archive_path") do
              WP2_ARCHIVE.extract(IO::Memory.new(gz), ::Sebas::Platform::Update::Archive::Format::TarGz, into)
            end
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "rejects drive prefixes, alternate data streams, trailing dots and reserved device names" do
          into = wp2_extract_dir
          begin
            ["C:/sebas", "pkg/sebas:stream", "pkg/sebas.", "pkg/sebas ", "pkg/NUL.txt", "pkg/COM1"].each do |name|
              gz = wp2_tar_gz([wp2_tar_entry(name, "x".to_slice)])
              expect_raises(UpdateError, "unsafe_archive_path") do
                WP2_ARCHIVE.extract(IO::Memory.new(gz), ::Sebas::Platform::Update::Archive::Format::TarGz, into)
              end
            end
            Dir.exists?(into).should be_true
            Dir.children(into).should be_empty
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "rejects symlink and hardlink entries" do
          into = wp2_extract_dir
          begin
            link_name = Bytes.new(100, 0_u8)
            "/etc/passwd".to_slice.each_with_index { |b, i| link_name[i] = b }
            symlink = wp2_tar_entry("pkg/link", link_name, typeflag: '2')
            gz = wp2_tar_gz([wp2_tar_entry("pkg/", typeflag: '5'), symlink])
            expect_raises(UpdateError, "archive_link_rejected") do
              WP2_ARCHIVE.extract(IO::Memory.new(gz), ::Sebas::Platform::Update::Archive::Format::TarGz, into)
            end
            hard = wp2_tar_gz([wp2_tar_entry("pkg/hard", "other".to_slice, typeflag: '1')])
            expect_raises(UpdateError, "archive_link_rejected") do
              WP2_ARCHIVE.extract(IO::Memory.new(hard), ::Sebas::Platform::Update::Archive::Format::TarGz, into)
            end
            File.symlink?(into / "pkg" / "link").should be_false
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "rejects case-insensitive duplicates" do
          into = wp2_extract_dir
          begin
            gz = wp2_tar_gz([
              wp2_tar_entry("pkg/sebas", "a".to_slice),
              wp2_tar_entry("pkg/SEBAS", "b".to_slice),
            ])
            expect_raises(UpdateError, "archive_duplicate") do
              WP2_ARCHIVE.extract(IO::Memory.new(gz), ::Sebas::Platform::Update::Archive::Format::TarGz, into)
            end
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "enforces the entry-count limit" do
          into = wp2_extract_dir
          begin
            gz = wp2_tar_gz((0..4).map { |i| wp2_tar_entry("pkg/f#{i}", "x".to_slice) })
            expect_raises(UpdateError, "archive_limit") do
              WP2_ARCHIVE.extract(IO::Memory.new(gz), ::Sebas::Platform::Update::Archive::Format::TarGz, into, max_entries: 3)
            end
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "aborts mid-stream when expanded bytes exceed the limit (gzip bomb shape)" do
          into = wp2_extract_dir
          begin
            # 4 MiB 零字节 gzip 后很小；限额注入 1 MiB，边解压边累计必须中止。
            bomb = wp2_tar_gz([wp2_tar_entry("pkg/bomb", Bytes.new(4 * 1024 * 1024, 0_u8))])
            bomb.size.should be < 64 * 1024
            expect_raises(UpdateError, "archive_limit") do
              WP2_ARCHIVE.extract(IO::Memory.new(bomb), ::Sebas::Platform::Update::Archive::Format::TarGz, into, max_expanded: 1024_i64 * 1024)
            end
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "rejects a truncated archive (declared size larger than data)" do
          into = wp2_extract_dir
          begin
            gz = wp2_tar_gz([wp2_tar_entry("pkg/sebas", "abc".to_slice)])
            cut = IO::Memory.new(gz[0, gz.size // 2])
            expect_raises(Exception) do
              WP2_ARCHIVE.extract(cut, ::Sebas::Platform::Update::Archive::Format::TarGz, into)
            end
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "extracts a well-formed zip (windows bundle shape)" do
          into = wp2_extract_dir
          begin
            zip = wp2_zip([{"sebas-windows-x86_64/", ""}, {"sebas-windows-x86_64/sebas.exe", "exe"}, {"sebas-windows-x86_64/sqlite3.dll", "dll"}])
            result = WP2_ARCHIVE.extract(IO::Memory.new(zip), ::Sebas::Platform::Update::Archive::Format::Zip, into)
            result.root.should eq("sebas-windows-x86_64")
            File.read(into / "sebas-windows-x86_64" / "sebas.exe").should eq("exe")
            File.read(into / "sebas-windows-x86_64" / "sqlite3.dll").should eq("dll")
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "rejects traversal and duplicates in zip" do
          into = wp2_extract_dir
          begin
            evil = wp2_zip([{"../evil", "x"}])
            expect_raises(UpdateError, "unsafe_archive_path") do
              WP2_ARCHIVE.extract(IO::Memory.new(evil), ::Sebas::Platform::Update::Archive::Format::Zip, into)
            end
            dup = wp2_zip([{"pkg/a", "1"}, {"pkg/A", "2"}])
            expect_raises(UpdateError, "archive_duplicate") do
              WP2_ARCHIVE.extract(IO::Memory.new(dup), ::Sebas::Platform::Update::Archive::Format::Zip, into)
            end
          ensure
            FileUtils.rm_rf(into)
          end
        end

        it "never creates links from zip entries (content of a symlink-shaped entry lands as a plain file)" do
          into = wp2_extract_dir
          begin
            zip = wp2_zip([{"pkg/sebas", "/etc/passwd"}])
            WP2_ARCHIVE.extract(IO::Memory.new(zip), ::Sebas::Platform::Update::Archive::Format::Zip, into)
            File.symlink?(into / "pkg" / "sebas").should be_false
            File.file?(into / "pkg" / "sebas").should be_true
          ensure
            FileUtils.rm_rf(into)
          end
        end
      end
    end
  end
end
