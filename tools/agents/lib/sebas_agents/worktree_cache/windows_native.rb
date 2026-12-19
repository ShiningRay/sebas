# frozen_string_literal: true

require "fiddle/import"

module SebasAgents
  module WorktreeCache
    # Windows junction/subst 的归属核验。只在 Windows 真机加载，避免 macOS/Linux 依赖 Fiddle/Win32。
    module WindowsNative
      extend Fiddle::Importer
      dlload "kernel32"
      extern "unsigned int GetFileAttributesW(void*)"
      extern "void* CreateFileW(void*, unsigned int, unsigned int, void*, unsigned int, unsigned int, void*)"
      extern "int DeviceIoControl(void*, unsigned int, void*, unsigned int, void*, unsigned int, void*, void*)"
      extern "int CloseHandle(void*)"
      extern "unsigned int QueryDosDeviceW(void*, void*, unsigned int)"
      extern "int RemoveDirectoryW(void*)"

      INVALID_FILE_ATTRIBUTES = 0xFFFFFFFF
      INVALID_HANDLE_VALUE = (1 << (8 * [0].pack("J").bytesize)) - 1
      FILE_ATTRIBUTE_DIRECTORY = 0x10
      FILE_ATTRIBUTE_REPARSE_POINT = 0x400
      GENERIC_READ = 0x80000000
      FILE_SHARE_READ_WRITE_DELETE = 0x7
      OPEN_EXISTING = 3
      FILE_FLAG_BACKUP_SEMANTICS = 0x02000000
      FILE_FLAG_OPEN_REPARSE_POINT = 0x00200000
      FSCTL_GET_REPARSE_POINT = 0x000900A8
      IO_REPARSE_TAG_MOUNT_POINT = 0xA0000003
      BUFFER_SIZE = 16 * 1024

      module_function

      def system_exe(name)
        File.join(ENV.fetch("SystemRoot"), "System32", "#{name}.exe").tr("/", "\\")
      end

      def query_dos_device(drive)
        input = wide(drive)
        output = Fiddle::Pointer.malloc(BUFFER_SIZE)
        length = QueryDosDeviceW(input, output, BUFFER_SIZE)
        return nil if length.zero?
        raise Error, "QueryDosDeviceW(#{drive}) 返回缓冲不足" if length >= BUFFER_SIZE

        output.to_s(length * 2).force_encoding("UTF-16LE").encode("UTF-8").split("\0").first
      end

      def junction_target(path)
        attributes = GetFileAttributesW(wide(path))
        return nil if attributes == INVALID_FILE_ATTRIBUTES
        return nil unless (attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) == (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)

        handle = CreateFileW(
          wide(path), GENERIC_READ, FILE_SHARE_READ_WRITE_DELETE, nil,
          OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nil
        )
        if handle.to_i == INVALID_HANDLE_VALUE
          raise Error, "CreateFileW(#{path}) 失败：#{Fiddle.last_error}"
        end

        output = Fiddle::Pointer.malloc(BUFFER_SIZE)
        returned = Fiddle::Pointer.malloc(4)
        ok = DeviceIoControl(handle, FSCTL_GET_REPARSE_POINT, nil, 0, output, BUFFER_SIZE, returned, nil)
        raise Error, "DeviceIoControl(#{path}) 失败：#{Fiddle.last_error}" if ok.zero?

        bytes = output.to_s(returned[0, 4].unpack1("V"))
        return nil unless bytes.bytesize >= 16
        return nil unless bytes[0, 4].unpack1("V") == IO_REPARSE_TAG_MOUNT_POINT

        offset = bytes[8, 2].unpack1("v")
        length = bytes[10, 2].unpack1("v")
        return nil if length.zero? || 16 + offset + length > bytes.bytesize

        bytes[16 + offset, length].force_encoding("UTF-16LE").encode("UTF-8")
      ensure
        CloseHandle(handle) if handle && handle.to_i != INVALID_HANDLE_VALUE
      end

      def remove_junction(path, expected_target: nil)
        current = junction_target(path)
        raise Error, "拒绝删除非 junction：#{path}" unless current
        if expected_target && normalize(current) != normalize(expected_target)
          raise Error, "junction 目标已变化，拒绝删除：#{path}"
        end

        result = RemoveDirectoryW(wide(path))
        raise Error, "RemoveDirectoryW(#{path}) 失败：#{Fiddle.last_error}" if result.zero?
      end

      def normalize(path)
        expanded = File.expand_path(path).tr("\\", "/").sub(%r{/+\z}, "").downcase
        expanded = expanded.sub(%r{\A//\?/}, "")
        expanded = expanded.sub(%r{\A//\./}, "")
        expanded = expanded.sub(/\A\/\?\?/, "")
        expanded = expanded.sub(%r{\A/([A-Za-z]:/)}, '\\1')
        expanded
      end

      def wide(path)
        Fiddle::Pointer["#{path}\0".encode("UTF-16LE")]
      end
      private_class_method :wide
    end
  end
end
