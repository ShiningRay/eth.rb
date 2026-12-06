# Copyright (c) 2016-2025 The Ruby-Eth Contributors
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

# -*- encoding : ascii-8bit -*-

# Provides the {Eth} module.
module Eth

  # Provides a Ruby implementation of the Ethereum Application Binary Interface (ABI).
  module Abi

    # Provides a utility module to assist decoding ABIs.
    module Decoder
      extend self

      # Decodes a specific value, either static or dynamic.
      #
      # @param type [Eth::Abi::Type] type to be decoded.
      # @param arg [String] encoded type data string.
      # @return [String] the decoded data for the type.
      # @raise [DecodingError] if decoding fails for type.
      def type(type, arg)
        if %w(string bytes).include?(type.base_type) and type.sub_type.empty? and type.dimensions.empty?
          raise DecodingError, "Not enough data for string/bytes length" if arg.nil? || arg.bytesize < 32
          l = Util.deserialize_big_endian_to_int arg[0, 32]
          data = arg[32..-1] || ""

          # the payload must hold the declared length plus its zero padding;
          # trailing data beyond this object is ignored like ethers does
          raise DecodingError, "Wrong data size for string/bytes object" if data.bytesize < Util.ceil32(l)

          # decoded strings and bytes; `string` is tagged UTF-8 like the
          # ABI spec assumes, `bytes` stays binary so arbitrary payloads
          # keep comparing equal
          if type.base_type == "string"
            data[0, l].force_encoding(Encoding::UTF_8)
          else
            data[0, l].b
          end
        elsif type.base_type == "tuple" && type.dimensions.empty?
          offset = 0
          result = []
          raise DecodingError, "Cannot decode tuples without known components" if type.components.nil?
          if type.components.empty?
            # the empty tuple `()` encodes as zero bytes and decodes to `[]`
            return []
          end
          raise DecodingError, "Not enough data for tuple" if arg.nil?

          head_offset = 0
          dynamic_offsets = []
          type.components.each_with_index do |component, index|
            if component.dynamic?
              raise DecodingError, "Offset out of bounds" if head_offset + 32 > arg.bytesize
              pointer = Util.deserialize_big_endian_to_int arg[head_offset, 32]
              dynamic_offsets << [index, pointer]
              head_offset += 32
            else
              size = component.size
              raise DecodingError, "Offset out of bounds" if head_offset + size > arg.bytesize
              head_offset += size
            end
          end

          dynamic_ranges = tuple_dynamic_ranges(dynamic_offsets, arg.bytesize, head_offset)

          type.components.each_with_index do |component, index|
            if component.dynamic?
              pointer, next_offset = dynamic_ranges[index]
              raise DecodingError, "Offset out of bounds" if pointer > arg.bytesize || next_offset > arg.bytesize
              raise DecodingError, "Offset out of bounds" if next_offset < pointer
              result << type(component, arg[pointer, next_offset - pointer])
              offset += 32
            else
              size = component.size
              raise DecodingError, "Offset out of bounds" if offset + size > arg.bytesize
              result << type(component, arg[offset, size])
              offset += size
            end
          end
          result
        elsif type.dynamic? && !type.dimensions.empty? && type.dimensions.last == 0
          l = Util.deserialize_big_endian_to_int arg[0, 32]
          nested_sub = type.nested_sub

          if nested_sub.dynamic?
            raise DecodingError, "Wrong data size for dynamic array" unless arg.bytesize >= 32 + 32 * l
            offsets = (0...l).map do |i|
              off = Util.deserialize_big_endian_to_int arg[32 + 32 * i, 32]
              raise DecodingError, "Offset out of bounds" if off < 32 * l || off > arg.bytesize - 64
              off
            end
            # a tail runs until the next distinct offset, so two elements
            # sharing an offset decode from the same region like ethers
            next_offsets = offsets.map { |off| offsets.find { |candidate| candidate > off } }
            offsets.each_with_index.map do |off, index|
              start = 32 + off
              stop = next_offsets[index] ? 32 + next_offsets[index] : arg.bytesize
              raise DecodingError, "Offset out of bounds" if stop > arg.bytesize || stop < start
              type(nested_sub, arg[start, stop - start])
            end
          else
            raise DecodingError, "Wrong data size for dynamic array" unless arg.bytesize >= 32 + nested_sub.size * l
            # decoded dynamic-sized arrays with static sub-types
            (0...l).map { |i| type(nested_sub, arg[32 + nested_sub.size * i, nested_sub.size]) }
          end
        elsif !type.dimensions.empty?
          l = type.dimensions.last
          nested_sub = type.nested_sub

          if nested_sub.dynamic?
            raise DecodingError, "Wrong data size for static array" unless arg.bytesize >= 32 * l
            offsets = (0...l).map do |i|
              off = Util.deserialize_big_endian_to_int arg[32 * i, 32]
              raise DecodingError, "Offset out of bounds" if off < 32 * l || off > arg.bytesize - 32
              off
            end
            next_offsets = offsets.map { |off| offsets.find { |candidate| candidate > off } }
            offsets.each_with_index.map do |off, i|
              stop = next_offsets[i] || arg.bytesize
              raise DecodingError, "Offset out of bounds" if stop < off
              type(nested_sub, arg[off, stop - off])
            end
          else
            raise DecodingError, "Wrong data size for static array" unless arg.bytesize >= nested_sub.size * l

            # decoded static-size arrays with static sub-types
            (0...l).map { |i| type(nested_sub, arg[nested_sub.size * i, nested_sub.size]) }
          end
        else

          # decoded primitive types
          primitive_type type, arg
        end
      end

      # Decodes primitive types.
      #
      # @param type [Eth::Abi::Type] type to be decoded.
      # @param data [String] encoded primitive type data string.
      # @return [String] the decoded data for the type.
      # @raise [DecodingError] if decoding fails for type.
      def primitive_type(type, data)
        case type.base_type
        when "address"

          # decoded address with 0x-prefix; the output is lower-case hex that
          # does not depend on the EIP-55 checksum, so a correctly sized word
          # is built directly instead of going through
          # `Address.new(...).to_s`, which would cost two keccak rounds and two
          # 40-character scans per address. Other lengths keep the original
          # validation path so its error stays the same.
          raise DecodingError, "Not enough data for address" if data.nil? || data.bytesize < 20
          if data.bytesize == 32

            # an address occupies the low 20 bytes; dirty high bytes are
            # malformed encoding, which ethers rejects as well
            raise DecodingError, "Invalid address: non-zero high bytes" unless data[0, 12].each_byte.all?(&:zero?)
            Util.prefix_hex(Util.bin_to_hex(data[12..-1]))
          else
            Address.new(Util.bin_to_hex data[12..-1]).to_s.downcase
          end
        when "string", "bytes"
          if type.sub_type.empty?
            raise DecodingError, "Not enough data for string/bytes length" if data.nil? || data.bytesize < 32
            size = Util.deserialize_big_endian_to_int data[0, 32]
            raise DecodingError, "Wrong data size for string/bytes object" if data.bytesize - 32 < size

            # decoded dynamic-sized array
            decoded = data[32..-1][0, size]
            type.base_type == "string" ? decoded.force_encoding(Encoding::UTF_8) : decoded.b
          else

            # decoded static-sized array
            raise DecodingError, "Not enough data for #{type}" if data.nil? || data.bytesize < type.sub_type.to_i
            data[0, type.sub_type.to_i].b
          end
        when "hash"
          raise DecodingError, "Not enough data for #{type}" if data.nil? || data.bytesize < 32

          # decoded hash, left-padded in its 32-byte word
          data[(32 - type.sub_type.to_i), type.sub_type.to_i]
        when "uint"
          raise DecodingError, "Not enough data for uint" if data.nil? || data.bytesize < 32
          u = Util.deserialize_big_endian_to_int data

          # canonical data uses only the low `N` bits; garbage in the upper
          # bits is masked away like ethers does instead of leaking through
          u & (2 ** type.sub_type.to_i - 1)
        when "int"
          raise DecodingError, "Not enough data for int" if data.nil? || data.bytesize < 32
          bits = type.sub_type.to_i
          u = Util.deserialize_big_endian_to_int(data) & (2 ** bits - 1)
          i = u >= 2 ** (bits - 1) ? (u - 2 ** bits) : u

          # decoded integer
          i
        when "ureal", "ufixed"
          high, low = type.sub_type.split("x").map(&:to_i)

          # decoded unsigned fixed point numeric
          Util.deserialize_big_endian_to_int(data) * 1.0 / 2 ** low
        when "real", "fixed"
          high, low = type.sub_type.split("x").map(&:to_i)
          u = Util.deserialize_big_endian_to_int data
          i = u >= 2 ** (high + low - 1) ? (u - 2 ** (high + low)) : u

          # decoded fixed point numeric
          i * 1.0 / 2 ** low
        when "bool"

          # a bool is a uint8 restricted to 0 or 1, left-padded to 32 bytes, so
          # every byte ahead of the last must be zero and the last must be
          # either 0 or 1; anything else is a malformed encoding
          raise DecodingError, "Invalid boolean: non-zero high bytes" unless data[0...-1].to_s.each_byte.all?(&:zero?)
          case data[-1]
          when Constant::BYTE_ONE

            # decoded boolean true
            true
          when Constant::BYTE_ZERO, nil

            # decoded boolean false
            false
          else
            raise DecodingError, "Invalid boolean: last byte is neither 0 nor 1"
          end
        else
          raise DecodingError, "Unknown primitive type: #{type.base_type}"
        end
      end

      private

      # Computes the byte ranges for dynamic tuple components.
      #
      # @param offsets [Array<Array(Integer, Integer)>] list of tuples containing the component index and pointer.
      # @param total_size [Integer] total number of bytes available for the tuple.
      # @param head_size [Integer] size in bytes of the tuple head.
      # @return [Hash{Integer=>Array(Integer, Integer)}] mapping component index to a [start, stop) range.
      # @raise [DecodingError] if the encoded offsets overlap or leave the tuple head.
      def tuple_dynamic_ranges(offsets, total_size, head_size)
        ranges = {}
        pointers = offsets.map { |(_, pointer)| pointer }
        distinct = pointers.uniq.sort
        offsets.each do |index, pointer|
          raise DecodingError, "Offset out of bounds" if pointer < head_size || pointer > total_size
          next_pointer = distinct.find { |candidate| candidate > pointer } || total_size
          raise DecodingError, "Offset out of bounds" if next_pointer > total_size
          ranges[index] = [pointer, next_pointer]
        end
        ranges
      end
    end
  end
end
