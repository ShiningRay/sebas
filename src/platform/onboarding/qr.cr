# 自带的极简二维码编码器（M8.7-WP1，#820）。
#
# 只覆盖扫码建 Bot 需要的形状：byte 模式、纠错 L/M/Q/H、版本 1..40 自动选择。
# 不引入第三方 QR shard 的理由见 docs/design/proposals/channel-qr-onboarding.md §4。
#
# 实现按 ISO/IEC 18004 流水线拆成四段，各自可独立验证：
#   1. 数据编码：模式指示符 → 字符计数 → 字节流 → 终止符 → 填充成码字
#   2. 纠错编码：GF(256) 上的 Reed-Solomon，按块算纠错码字后交织
#   3. 矩阵放置：功能图形 → 数据位蛇形填充 → 格式信息 / 版本信息
#   4. 掩码择优：对 8 种掩码各算一次惩罚分，取最小者

require "./qr_tables"

module Sebas
  module Platform
    module Onboarding
      module QR
        # 纠错等级。索引即 QRTables 里的列序。
        enum EcLevel
          L
          M
          Q
          H

          def index : Int32
            case self
            in .l? then 0
            in .m? then 1
            in .q? then 2
            in .h? then 3
            end
          end

          # 格式信息里的 2 位编码，注意不是顺序值（ISO/IEC 18004 表 12）。
          def format_bits : Int32
            case self
            in .l? then 0b01
            in .m? then 0b00
            in .q? then 0b11
            in .h? then 0b10
            end
          end
        end

        class Error < Exception
        end

        # 编码结果。`modules[row][col]` 为 true 表示该模块是深色。
        class Matrix
          getter size : Int32
          getter modules : Array(Array(Bool))
          getter version : Int32
          getter ec_level : EcLevel

          def initialize(@version : Int32, @ec_level : EcLevel, @modules : Array(Array(Bool)))
            @size = @modules.size
          end

          def [](row : Int32, col : Int32) : Bool
            @modules[row][col]
          end

          # 对拍用：把矩阵转成 '1'/'0' 行数组，便于和外部实现逐位比较。
          def to_rows : Array(String)
            @modules.map(&.map { |dark| dark ? '1' : '0' }.join)
          end
        end

        # ------------------------------------------------------------------
        # 1. 容量与数据编码
        # ------------------------------------------------------------------

        # byte 模式的字符计数位宽：版本 1..9 为 8 位，10..40 为 16 位。
        def self.char_count_bits(version : Int32) : Int32
          version <= 9 ? 8 : 16
        end

        def self.data_codewords(version : Int32, ec : EcLevel) : Int32
          total = QRTables::TOTAL_CODEWORDS[version - 1]
          ec_total = QRTables::EC_CODEWORDS[(version - 1) * 4 + ec.index]
          total - ec_total
        end

        # 该版本该等级下 byte 模式最多能放多少字节。
        def self.capacity_bytes(version : Int32, ec : EcLevel) : Int32
          bits = data_codewords(version, ec) * 8
          (bits - 4 - char_count_bits(version)) // 8
        end

        # 选最小的能装下 payload 的版本。
        def self.choose_version(payload_size : Int32, ec : EcLevel, min_version : Int32 = 1) : Int32
          version = (min_version..40).find { |v| capacity_bytes(v, ec) >= payload_size }
          raise Error.new("内容过长：#{payload_size} 字节超出 40 版 #{ec} 容量") unless version
          version
        end

        # 生成数据码字（不含纠错）：模式 -> 计数 -> 数据 -> 终止符 -> 填充。
        def self.data_bytes(payload : Bytes, version : Int32, ec : EcLevel) : Array(UInt8)
          capacity = data_codewords(version, ec)
          bits = [] of Bool

          # 模式指示符 0100 = byte 模式。
          [false, true, false, false].each { |bit| bits << bit }

          count_bits = char_count_bits(version)
          (count_bits - 1).downto(0) do |i|
            bits << (((payload.size >> i) & 1) == 1)
          end

          payload.each do |byte|
            7.downto(0) { |i| bits << (((byte >> i) & 1) == 1) }
          end

          if bits.size > capacity * 8
            raise Error.new("数据位超容量：#{bits.size} > #{capacity * 8}")
          end

          # 终止符最多 4 位 0。
          terminator = [4, capacity * 8 - bits.size].min
          terminator.times { bits << false }

          # 补齐到字节边界。
          while bits.size % 8 != 0
            bits << false
          end

          codewords = [] of UInt8
          bits.each_slice(8) do |slice|
            byte = 0
            slice.each { |bit| byte = (byte << 1) | (bit ? 1 : 0) }
            codewords << byte.to_u8
          end

          # 交替填充 0xEC / 0x11。
          pads = [0xEC_u8, 0x11_u8]
          index = 0
          while codewords.size < capacity
            codewords << pads[index % 2]
            index += 1
          end
          codewords
        end

        # ------------------------------------------------------------------
        # 2. Reed-Solomon 纠错
        # ------------------------------------------------------------------

        # GF(256) 的指数/对数表，本原多项式 x^8 + x^4 + x^3 + x^2 + 1 (0x11D)。
        record Galois, exp : Array(Int32), log : Array(Int32)

        @@galois : Galois?

        def self.galois : Galois
          @@galois ||= begin
            exp = Array(Int32).new(512, 0)
            log = Array(Int32).new(256, 0)
            x = 1
            255.times do |i|
              exp[i] = x
              log[x] = i
              x <<= 1
              x ^= 0x11D if x >= 0x100
            end
            (255...512).each { |i| exp[i] = exp[i - 255] }
            Galois.new(exp, log)
          end
        end

        def self.gf_mul(a : Int32, b : Int32) : Int32
          return 0 if a == 0 || b == 0
          g = galois
          g.exp[g.log[a] + g.log[b]]
        end

        # 生成多项式 g(x) = (x - α^0)(x - α^1)...(x - α^(degree-1))，系数按高次在前。
        def self.generator_poly(degree : Int32) : Array(Int32)
          poly = [1]
          degree.times do |i|
            factor = galois.exp[i]
            next_poly = Array(Int32).new(poly.size + 1, 0)
            poly.each_with_index do |coef, pos|
              next_poly[pos] ^= coef
              next_poly[pos + 1] ^= gf_mul(coef, factor)
            end
            poly = next_poly
          end
          poly
        end

        # 返回 data 的 degree 个纠错码字。
        def self.ec_bytes(data : Array(UInt8), degree : Int32) : Array(UInt8)
          generator = generator_poly(degree)
          remainder = Array(Int32).new(degree, 0)
          data.each do |byte|
            factor = (byte.to_i ^ remainder[0]) & 0xFF
            remainder.shift
            remainder << 0
            generator.each_with_index do |coef, i|
              next if i == 0
              remainder[i - 1] ^= gf_mul(coef, factor)
            end
          end
          remainder.map(&.to_u8)
        end

        # 把数据码字按块切分、各自算纠错、再交织成最终码字序列。
        def self.final_codewords(codewords : Array(UInt8), version : Int32, ec : EcLevel) : Array(UInt8)
          total = QRTables::TOTAL_CODEWORDS[version - 1]
          ec_total = QRTables::EC_CODEWORDS[(version - 1) * 4 + ec.index]
          num_blocks = QRTables::EC_BLOCKS[(version - 1) * 4 + ec.index]
          ec_per_block = ec_total // num_blocks
          data_total = total - ec_total
          long_len = data_total // num_blocks + 1
          num_long = data_total % num_blocks
          num_short = num_blocks - num_long
          short_len = long_len - 1

          blocks = [] of Array(UInt8)
          offset = 0
          num_short.times do
            blocks << codewords[offset, short_len].dup
            offset += short_len
          end
          num_long.times do
            blocks << codewords[offset, long_len].dup
            offset += long_len
          end

          result = [] of UInt8
          # 数据码字交织：按列（第 i 个码字）遍历各块，短块自动跳过越界。
          (0...long_len).each do |i|
            blocks.each { |block| result << block[i] if i < block.size }
          end
          # 纠错码字交织。
          ecs = blocks.map { |block| ec_bytes(block, ec_per_block) }
          (0...ec_per_block).each do |i|
            ecs.each { |ecc| result << ecc[i] }
          end

          raise Error.new("码字数量不符：#{result.size} != #{total}") unless result.size == total
          result
        end

        # ------------------------------------------------------------------
        # 3. 矩阵放置
        # ------------------------------------------------------------------

        # 功能图形（定位、分隔、定时、校正、版本信息、深色模块）。
        # 未占用的格子留 nil，供数据填充时判定。
        def self.function_matrix(version : Int32) : Array(Array(Bool?))
          size = version * 4 + 17
          mods = Array(Array(Bool?)).new(size) { Array(Bool?).new(size, nil) }

          place_probe(mods, 0, 0)
          place_probe(mods, 0, size - 7)
          place_probe(mods, size - 7, 0)

          # 定时图形。
          (8...(size - 8)).each do |i|
            mods[6][i] = i.even?
            mods[i][6] = i.even?
          end

          # 校正图形。
          coords = QRTables::ALIGNMENT_COORDS[version - 1]
          unless coords.empty?
            count = coords.size
            coords.each_with_index do |row, i|
              coords.each_with_index do |col, j|
                # 三个角上的会压在定位图形上，跳过。
                next if (i == 0 && j == 0) || (i == 0 && j == count - 1) || (i == count - 1 && j == 0)
                place_alignment(mods, row, col)
              end
            end
          end

          # 版本信息（版本 >= 7）。
          if version >= 7
            bits = version_bits(version)
            (0...18).each do |i|
              dark = ((bits >> i) & 1) == 1
              mods[i // 3][i % 3 + size - 11] = dark
              mods[i % 3 + size - 11][i // 3] = dark
            end
          end

          # 深色模块。
          mods[size - 8][8] = true

          # 格式信息区（两处 L 形）先占位，避免数据位铺进这些格子把后续位整体错位。
          # 真正的 15 位格式串在 place_format 里按纠错等级与掩码写入。
          [0, 1, 2, 3, 4, 5, 7, 8].each do |i|
            mods[i][8] = false
            mods[8][i] = false
          end
          (0..7).each do |i|
            mods[8][size - 1 - i] = false
            mods[size - 1 - i][8] = false
          end

          mods
        end

        # 定位图形 9x9 局部图案（含外圈浅色分隔符）：外圈全浅，次圈全深，
        # 中心 3x3 全深。取值 nil 表示该格在图案之外，调用方不应写入。
        PROBE_PATTERN = [
          [false, false, false, false, false, false, false, false, false],
          [false, true, true, true, true, true, true, true, false],
          [false, true, false, false, false, false, false, true, false],
          [false, true, false, true, true, true, false, true, false],
          [false, true, false, true, true, true, false, true, false],
          [false, true, false, true, true, true, false, true, false],
          [false, true, false, false, false, false, false, true, false],
          [false, true, true, true, true, true, true, true, false],
          [false, false, false, false, false, false, false, false, false],
        ]

        # 以图案中心（偏移 0,0）为原点取值。
        def self.probe_module(row_offset : Int32, col_offset : Int32) : Bool?
          row = row_offset + 1
          col = col_offset + 1
          return if row < 0 || row >= PROBE_PATTERN.size
          return if col < 0 || col >= PROBE_PATTERN.size
          PROBE_PATTERN[row][col]
        end

        def self.place_probe(mods : Array(Array(Bool?)), row : Int32, col : Int32)
          size = mods.size
          (-1..7).each do |row_offset|
            (-1..7).each do |col_offset|
              target_row = row + row_offset
              target_col = col + col_offset
              next if target_row < 0 || target_row >= size || target_col < 0 || target_col >= size
              dark = probe_module(row_offset, col_offset)
              mods[target_row][target_col] = dark unless dark.nil?
            end
          end
        end

        def self.place_alignment(mods : Array(Array(Bool?)), row : Int32, col : Int32)
          (-2..2).each do |row_offset|
            (-2..2).each do |col_offset|
              dark = [row_offset.abs, col_offset.abs].max != 1
              mods[row + row_offset][col + col_offset] = dark
            end
          end
        end

        # BCH(18,6)，生成多项式 0x1F25。
        def self.version_bits(version : Int32) : Int32
          value = version << 12
          remainder = value
          17.downto(12) do |i|
            remainder ^= 0x1F25 << (i - 12) if ((remainder >> i) & 1) == 1
          end
          value | remainder
        end

        # BCH(15,5)，生成多项式 0x537，再与 0x5412 掩码。
        def self.format_bits(ec : EcLevel, mask : Int32) : Int32
          value = (ec.format_bits << 3) | mask
          data = value << 10
          remainder = data
          14.downto(10) do |i|
            remainder ^= 0x537 << (i - 10) if ((remainder >> i) & 1) == 1
          end
          (data | remainder) ^ 0x5412
        end

        def self.mask_condition(mask : Int32, row : Int32, col : Int32) : Bool
          case mask
          when 0 then (row + col) % 2 == 0
          when 1 then row % 2 == 0
          when 2 then col % 3 == 0
          when 3 then (row + col) % 3 == 0
          when 4 then (row // 2 + col // 3) % 2 == 0
          when 5 then (row * col) % 2 + (row * col) % 3 == 0
          when 6 then ((row * col) % 2 + (row * col) % 3) % 2 == 0
          else        ((row * col) % 3 + (row + col) % 2) % 2 == 0
          end
        end

        # 把码字铺进矩阵（蛇形），并施加掩码。
        def self.place_data(mods : Array(Array(Bool?)), codewords : Array(UInt8), mask : Int32)
          size = mods.size
          bit_index = 0
          col = size - 1
          upward = true
          while col > 0
            col -= 1 if col == 6
            (0...size).each do |step|
              row = upward ? size - 1 - step : step
              # 同一行的左右两列成对填充，右列在前。
              2.times do |offset|
                c = col - offset
                next unless mods[row][c].nil?
                bit = if bit_index < codewords.size * 8
                        byte = codewords[bit_index // 8]
                        ((byte >> (7 - bit_index % 8)) & 1) == 1
                      else
                        false
                      end
                mods[row][c] = bit ^ mask_condition(mask, row, c)
                bit_index += 1
              end
            end
            upward = !upward
            col -= 2
          end
        end

        # 写格式信息（依赖纠错等级与掩码）。
        def self.place_format(mods : Array(Array(Bool?)), ec : EcLevel, mask : Int32)
          size = mods.size
          bits = format_bits(ec, mask)
          (0...15).each do |i|
            dark = ((bits >> i) & 1) == 1
            if i < 6
              mods[i][8] = dark
            elsif i < 8
              mods[i + 1][8] = dark
            else
              # 位 8..14 自 size-7 起向下排到 size-1（ISO 18004 图 25）。
              mods[size - 15 + i][8] = dark
            end

            if i < 8
              mods[8][size - i - 1] = dark
            elsif i < 9
              mods[8][15 - i] = dark
            else
              mods[8][15 - i - 1] = dark
            end
          end
          mods[size - 8][8] = true
        end

        # ------------------------------------------------------------------
        # 4. 掩码择优
        # ------------------------------------------------------------------

        # N3 的两个 11 位特征窗口。
        N3_PATTERNS = [0b10111010000, 0b00001011101]

        # 惩罚分：三条图形规则 + 一条深色比例规则。
        def self.penalty(mods : Array(Array(Bool))) : Int32
          lines = mods + (0...mods.size).map { |col| (0...mods.size).map { |row| mods[row][col] } }
          run_penalty(lines) + block_penalty(mods) + finder_penalty(lines) + balance_penalty(mods)
        end

        # N1：同色连续 >= 5，每条游程罚 3 + (len - 5)。
        def self.run_penalty(lines : Array(Array(Bool))) : Int32
          score = 0
          lines.each do |line|
            run = 1
            dark = line[0]
            (1...line.size).each do |i|
              if line[i] == dark
                run += 1
              else
                score += 3 + (run - 5) if run >= 5
                dark = line[i]
                run = 1
              end
            end
            score += 3 + (run - 5) if run >= 5
          end
          score
        end

        # N2：2x2 同色块，每块罚 3。
        def self.block_penalty(mods : Array(Array(Bool))) : Int32
          score = 0
          limit = mods.size - 1
          (0...limit).each do |row|
            (0...limit).each do |col|
              value = mods[row][col]
              if mods[row][col + 1] == value && mods[row + 1][col] == value &&
                 mods[row + 1][col + 1] == value
                score += 3
              end
            end
          end
          score
        end

        # N3：11 位窗口命中 10111010000 / 00001011101，每次罚 40。
        def self.finder_penalty(lines : Array(Array(Bool))) : Int32
          score = 0
          window_span = 11
          lines.each do |line|
            (0..(line.size - window_span)).each do |start|
              window = 0
              (0...window_span).each do |offset|
                window = (window << 1) | (line[start + offset] ? 1 : 0)
              end
              score += 40 if N3_PATTERNS.includes?(window)
            end
          end
          score
        end

        # N4：深色比例偏离 50%。k 按 5% 步进取整，与 ISO 口径一致。
        def self.balance_penalty(mods : Array(Array(Bool))) : Int32
          dark_count = 0
          mods.each { |line| line.each { |dark| dark_count += 1 if dark } }
          total = mods.size * mods.size
          # ceil(dark * 100 / total / 5) 用整数运算避免浮点误差：ceil(a / b) = (a + b - 1) // b。
          steps = (dark_count * 100 + total * 5 - 1) // (total * 5)
          (steps - 10).abs * 10
        end

        # ------------------------------------------------------------------
        # 对外入口
        # ------------------------------------------------------------------

        def self.encode(text : String, ec : EcLevel = EcLevel::M) : Matrix
          payload = text.to_slice
          version = choose_version(payload.size, ec)
          codewords = data_bytes(payload, version, ec)
          final = final_codewords(codewords, version, ec)
          base = function_matrix(version)

          best_mask = 0
          best_score = Int32::MAX
          best_mods : Array(Array(Bool))? = nil
          (0..7).each do |mask|
            mods = base.map(&.dup)
            place_data(mods, final, mask)
            place_format(mods, ec, mask)
            resolved = mods.map { |line| line.map { |cell| cell || false } }
            score = penalty(resolved)
            if score < best_score
              best_score = score
              best_mask = mask
              best_mods = resolved
            end
          end

          chosen = best_mods || raise Error.new("掩码选择失败：无候选矩阵")
          Matrix.new(version, ec, chosen)
        end

        # 终端渲染：半块字符两行一字，静区按模块数计（默认 4，规范下限）。
        def self.render(matrix : Matrix, margin : Int32 = 4) : String
          size = matrix.size
          padded = size + margin * 2

          dark_at = ->(row : Int32, col : Int32) do
            r = row - margin
            c = col - margin
            r >= 0 && r < size && c >= 0 && c < size && matrix.modules[r][c]
          end

          io = String::Builder.new
          row = 0
          while row < padded
            (0...padded).each do |col|
              top = dark_at.call(row, col)
              bottom = row + 1 < padded ? dark_at.call(row + 1, col) : false
              io << if top && bottom
                '\u2588'
              elsif top
                '\u2580'
              elsif bottom
                '\u2584'
              else
                ' '
              end
            end
            io << '\n'
            row += 2
          end
          io.to_s
        end
      end
    end
  end
end
