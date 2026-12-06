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

    # Encapsulates the module for non-standard packed encoding used in Solidity.
    module Packed

      # Provides a utility module to assist encoding ABIs.
      module Encoder
        extend self

        # Encodes a specific value, either static or dynamic in non-standard
        # packed encoding mode.
        #
        # @param type [Eth::Abi::Type, String] type to be encoded.
        # @param arg [String|Number] value to be encoded.
        # @return [String] the packed encoded type.
        # @raise [EncodingError] if value does not match type.
        # @raise [ValueOutOfBounds] if the value does not fit the type.
        # @raise [ArgumentError] if encoding fails for type.
        def type(type, arg)
          type = Type.parse(type) unless Type === type
          pack type, arg, false
        end

        private

        # Encodes one value in packed mode.
        #
        # @param type [Eth::Abi::Type] the type to encode.
        # @param arg [Object] the value to encode.
        # @param array_element [Boolean] true when the value sits inside an
        #   array, where Solidity pads every element to a multiple of 32 bytes.
        # @return [String] packed bytes.
        def pack(type, arg, array_element)
          if type.base_type == "tuple" && type.dimensions.empty?
            tuple type, arg, array_element
          elsif !type.dimensions.empty?
            raise EncodingError, "Expecting Array value: #{arg}" unless arg.is_a? Array
            required = type.dimensions.last
            if required != 0 && arg.size != required
              raise EncodingError, "Expecting #{required} elements: #{arg.size} provided"
            end
            nested_sub = type.nested_sub

            # array elements are encoded in place, but padded to words
            arg.map { |value| pack(nested_sub, value, true) }.join.b
          else
            scalar type, arg, array_element
          end
        end

        # Encodes a non-array value in packed mode.
        #
        # @param type [Eth::Abi::Type] the type to encode.
        # @param arg [Object] the value to encode.
        # @param array_element [Boolean] true when the value sits inside an array.
        # @return [String] packed bytes.
        def scalar(type, arg, array_element)
          case type.base_type
          when "uint"
            uint arg, type.sub_type.to_i / 8, array_element
          when "int"
            int arg, type.sub_type.to_i / 8, array_element
          when "bool"
            bool arg, array_element
          when "ureal", "ufixed"
            high, low = type.sub_type.split("x").map(&:to_i)
            ufixed arg, high / 8, low, array_element
          when "real", "fixed"
            high, low = type.sub_type.split("x").map(&:to_i)
            fixed arg, high / 8, low, array_element
          when "string"
            string arg
          when "bytes"
            if type.sub_type.empty?
              dynamic_bytes arg
            else
              bytes arg, type.sub_type.to_i, array_element
            end
          when "hash"
            # `hashN` denotes an N-byte digest; the historical aliases
            # `hash256`/`hash128` (bit widths) remain accepted and map to
            # 32/16 bytes
            digits = type.sub_type.to_i
            length = digits > 32 ? digits / 8 : digits
            hash arg, length, array_element
          when "address"
            address arg, array_element
          else
            raise EncodingError, "Unhandled type: #{type}"
          end
        end

        # Encodes unsigned integers at their natural width, or as a full word
        # with zero padding when part of an array.
        #
        # @param value [Numeric, String] the value to encode.
        # @param byte_size [Integer] the natural byte width.
        # @param padded [Boolean] true when the value is an array element.
        # @return [String] packed bytes.
        def uint(value, byte_size, padded = false)
          i = coerce_integer value
          width = padded ? 32 : byte_size
          raise ValueOutOfBounds, "Number out of range: #{value}" unless i >= 0 and i < 2 ** (byte_size * 8)
          Util.zpad_int i, width
        end

        # Encodes signed integers at their natural width using two's
        # complement, or sign extends to a full word when part of an array.
        #
        # @param value [Numeric, String] the value to encode.
        # @param byte_size [Integer] the natural byte width.
        # @param padded [Boolean] true when the value is an array element.
        # @return [String] packed bytes.
        def int(value, byte_size, padded = false)
          i = coerce_integer value
          bits = byte_size * 8
          raise ValueOutOfBounds, "Number out of range: #{value}" unless i >= -2 ** (bits - 1) and i < 2 ** (bits - 1)
          width = padded ? 32 : byte_size
          Util.zpad_int(i % 2 ** (width * 8), width)
        end

        # Encodes booleans as a single byte, or a full zero-padded word when
        # part of an array.
        #
        # @param value [Boolean, Integer] the value to encode.
        # @param padded [Boolean] true when the value is an array element.
        # @return [String] packed bytes.
        def bool(value, padded = false)
          v =
            case value
            when true, 1 then 1
            when false, 0 then 0
            else raise EncodingError, "Argument is not bool: #{value}"
            end
          padded ? Util.zpad_int(v) : (v.zero? ? Constant::BYTE_ZERO.b : Constant::BYTE_ONE.b)
        end

        # Encodes unsigned fixed-point numbers.
        def ufixed(value, byte_size, decimals, padded = false)
          n = coerce_number value
          raise ArgumentError, "Don't know how to handle this input." unless n.is_a? Numeric
          raise ValueOutOfBounds, value unless n >= 0 and n < 2 ** decimals
          uint((n * 10 ** decimals).to_i, byte_size, padded)
        end

        # Encodes signed fixed-point numbers.
        def fixed(value, byte_size, decimals, padded = false)
          n = coerce_number value
          raise ArgumentError, "Don't know how to handle this input." unless n.is_a? Numeric
          raise ValueOutOfBounds, value unless n >= -2 ** (decimals - 1) and n < 2 ** (decimals - 1)
          int((n * 10 ** decimals).to_i, byte_size, padded)
        end

        # Encodes fixed-length byte sequences. A value of exactly `length`
        # bytes is read as binary; a hex form of `2 * length` characters
        # (optionally `0x`-prefixed) is read as hex.
        #
        # @param value [String] the value to encode.
        # @param length [Integer] the byte width of the type.
        # @param padded [Boolean] true when the value is an array element.
        # @return [String] packed bytes.
        def bytes(value, length, padded = false)
          raise EncodingError, "Expecting String: #{value}" unless value.instance_of? String
          raw =
            if value.bytesize == length
              value.b
            elsif Util.prefixed?(value) || (value.size == length * 2 && Util.hex?(value))
              Util.hex_to_bin value
            else
              value.b
            end
          raise EncodingError, "Value must be #{length} bytes: #{value}" unless raw.bytesize == length
          padded ? raw + Constant::BYTE_ZERO * (32 - raw.bytesize) : raw
        end

        # Encodes dynamic `bytes` values in packed mode. A `0x`-prefixed
        # string is read as hex; everything else is raw binary.
        #
        # @param value [String] the value to encode.
        # @return [String] packed bytes.
        def dynamic_bytes(value)
          raise EncodingError, "Expecting String: #{value}" unless value.instance_of? String
          Util.prefixed?(value) ? Util.hex_to_bin(value) : value.b
        end

        # Encodes strings. Strings are never hex-decoded: `"0x41"` is the four
        # characters `0`, `x`, `4`, `1`, matching Solidity and ethers.
        #
        # @param value [String] the string to encode.
        # @return [String] packed bytes.
        def string(value)
          raise EncodingError, "Value must be a string: #{value}" unless value.is_a? String
          value.b
        end

        # Encodes tuples as the concatenation of their packed members.
        #
        # @param type [Eth::Abi::Type] the tuple type.
        # @param values [Array, Hash] the tuple value.
        # @param array_element [Boolean] true when the tuple is an array element.
        # @return [String] packed bytes.
        def tuple(type, values, array_element)
          unless values.is_a?(Hash) || values.is_a?(Array)
            raise EncodingError, "Expecting Hash or Array: #{values}"
          end
          raise EncodingError, "Cannot encode tuples without known components" if type.components.nil?
          raise EncodingError, "Expecting #{type.components.size} elements: #{values}" unless values.size == type.components.size
          values = values.transform_keys(&:to_s) if values.is_a?(Hash)

          type.components.each_with_index.map do |component, i|
            value = values.is_a?(Array) ? values[i] : values[component.name]
            pack component, value, array_element
          end.join.b
        end

        # Encodes a hash digest of `length` bytes.
        #
        # @param value [String] the binary or hex digest.
        # @param length [Integer] the digest length in bytes.
        # @param padded [Boolean] true when the value is an array element.
        # @return [String] packed bytes.
        def hash(value, length, padded = false)
          raise EncodingError, "Argument too long: #{value}" unless length > 0 and length <= 32
          bytes value, length, padded
        end

        # Encodes addresses as their 20 raw bytes, or a full left-padded word
        # when part of an array.
        #
        # @param value [Address, Integer, String] the address.
        # @param padded [Boolean] true when the value is an array element.
        # @return [String] packed bytes.
        def address(value, padded = false)
          raw =
            case value
            when Address
              Util.hex_to_bin value.to_s[2..-1]
            when Integer
              raise ValueOutOfBounds, "Address out of range: #{value}" if value < 0 or value >= 2 ** 160
              Util.zpad_int value, 20
            when String
              if value.bytesize == 20
                value.b
              elsif (value.size == 40 || (value.size == 42 && Util.prefixed?(value))) && Util.hex?(value)
                Util.hex_to_bin value
              else
                raise EncodingError, "Could not parse address: #{value}"
              end
            else
              raise EncodingError, "Could not parse address: #{value}"
            end
          raise EncodingError, "Could not parse address: #{value}" unless raw.bytesize == 20
          padded ? Util.zpad(raw, 32) : raw
        end

        # Coerces an integer-like value, accepting decimal and `0x` strings.
        #
        # @param value [Numeric, String] the value to coerce.
        # @return [Integer] the integer value.
        # @raise [ArgumentError] if the value is not an integer.
        def coerce_integer(value)
          n = coerce_number value
          raise ArgumentError, "Don't know how to handle this input: #{value}" unless n.is_a? Numeric
          if n.is_a?(BigDecimal)
            raise ValueOutOfBounds, "Number is not an integer: #{value}" unless n.frac.zero?
            n.to_i
          elsif n.is_a?(Integer)
            n
          else
            raise ValueOutOfBounds, "Number is not an integer: #{value}" unless n.is_a?(Float) && n.finite? && n == n.truncate
            n.to_i
          end
        end

        # Coerces numeric strings, keeping fractional decimals as BigDecimal.
        #
        # @param value [Numeric, String] the value to coerce.
        # @return [Numeric, String] the coerced value.
        def coerce_number(value)
          return value if value.is_a? Numeric
          if value.is_a?(String)
            stripped = value.strip
            return stripped.to_i(16) if stripped.match?(/\A-?0[xX][0-9a-fA-F]+\z/)
            return stripped.to_i if stripped.match?(/\A-?\d+\z/)
            return BigDecimal(stripped) if stripped.match?(/\A-?\d+(\.\d+)?\z/)
          end
          value
        end
      end
    end
  end
end
