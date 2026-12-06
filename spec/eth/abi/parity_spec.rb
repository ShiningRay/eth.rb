# -*- encoding : ascii-8bit -*-

require "spec_helper"

# Parity vectors against the official JavaScript library, ethers v6.17.0.
#
# Every expected hex string below was produced by ethers
# (`AbiCoder.defaultAbiCoder()` and `ethers.Interface`) and, for packed
# encoding, cross-checked against solc 0.8.28. They are hard-coded so the
# suite keeps running without Node or npm. Documented deviations live in the
# "known deviations" examples at the bottom.
describe "ABI parity with ethers v6" do
  describe "string vs bytes" do
    it "never hex-decodes string values" do
      # ethers: abi.encode(["string"], ["0x41"])
      expect(Util.bin_to_hex(Abi.encode(["string"], ["0x41"]))).to eq(
        "0000000000000000000000000000000000000000000000000000000000000020" \
        "0000000000000000000000000000000000000000000000000000000000000004" \
        "3078343100000000000000000000000000000000000000000000000000000000"
      )
      expect(Abi.decode(["string"], Abi.encode(["string"], ["0x41"]))).to eq(["0x41"])
    end

    it "hex-decodes bytes values" do
      # ethers: abi.encode(["bytes"], ["0x41"]) and ["0x4142"]
      expect(Util.bin_to_hex(Abi.encode(["bytes"], ["0x41"]))).to eq(
        "0000000000000000000000000000000000000000000000000000000000000020" \
        "0000000000000000000000000000000000000000000000000000000000000001" \
        "4100000000000000000000000000000000000000000000000000000000000000"
      )
      expect(Util.bin_to_hex(Abi.encode(["bytes"], ["0x4142"]))).to eq(
        "0000000000000000000000000000000000000000000000000000000000000020" \
        "0000000000000000000000000000000000000000000000000000000000000002" \
        "4142000000000000000000000000000000000000000000000000000000000000"
      )
      expect(Abi.decode(["bytes"], Abi.encode(["bytes"], ["0x41"]))).to eq(["\x41".b])
    end

    it "decodes dynamic bytes as binary" do
      decoded = Abi.decode(["bytes"], Abi.encode(["bytes"], ["\xff".b])).first
      expect(decoded).to eq("\xff".b)
      expect(decoded.encoding).to eq(Encoding::ASCII_8BIT)
    end

    it "counts string length in bytes, not characters" do
      # ethers: abi.encode(["string"], ["Moo \u00e9\u{1F680}"]) has length 10
      text = "Moo \u00e9\u{1F680}"
      encoded = Abi.encode(["string"], [text])
      expect(Util.bin_to_hex(encoded[0, 64])).to eq(Util.zpad_int(0x20).unpack1("H*") + Util.zpad_int(10).unpack1("H*"))
      expect(Abi.decode(["string"], encoded)).to eq([text])
    end
  end

  describe "empty tuples" do
    it "encodes as zero bytes and decodes to an empty list" do
      # ethers: abi.encode(["()"], [[]]) == "0x"; abi.decode(["()"], "0x") == [[]]
      expect(Abi.encode(["()"], [[]])).to eq("")
      expect(Abi.decode(["()"], "")).to eq([[]])
      expect(Abi::Type.parse("()").to_s).to eq("()")
      expect(Abi::Type.parse("()").size).to eq(0)
      expect(Abi::Type.parse("()").dynamic?).to be(false)
    end

    it "keeps empty tuple members inside larger values" do
      # ethers: abi.encode(["()","uint256"], [[], 5]) == abi.encode(["uint256"], [5])
      expect(Util.bin_to_hex(Abi.encode(["()", "uint256"], [[], 5]))).to eq(Util.zpad_int(5).unpack1("H*"))
      expect(Util.bin_to_hex(Abi.encode(["((),uint256)"], [[[], 7]]))).to eq(Util.zpad_int(7).unpack1("H*"))
      expect(Abi.decode(["(uint256,())"], Util.zpad_int(9))).to eq([[9, []]])
    end
  end

  describe "canonical tuple signatures" do
    let(:components) do
      [
        { "name" => "x", "type" => "uint256" },
        { "name" => "s", "type" => "string" },
      ]
    end

    it "expands tuple arrays in function selectors" do
      interface = {
        "name" => "f",
        "type" => "function",
        "inputs" => [{ "name" => "a", "type" => "tuple[]", "components" => components }],
      }
      expect(Abi::Function.type(interface["inputs"].first)).to eq("(uint256,string)[]")
      expect(Abi::Function.signature(interface)).to eq("f((uint256,string)[])")
      # ethers: iface.getFunction("f").selector
      expect(Abi::Function.selector(interface)).to eq("0x7f9296cc")
    end

    it "expands tuple arrays in event topics" do
      interface = {
        "name" => "E",
        "type" => "event",
        "inputs" => [{ "name" => "a", "type" => "tuple[]", "components" => components }],
      }
      expect(Abi::Event.signature(interface)).to eq("E((uint256,string)[])")
      # ethers: iface.getEvent("E").topicHash
      expect(Abi::Event.compute_topic(interface)).to eq("0x47dd1af9b432a9ae0029a61f9aeeae08676454938656f787904932c1aaa8851b")
    end

    it "expands nested tuple components" do
      input = {
        "type" => "tuple",
        "components" => [
          { "name" => "inner", "type" => "tuple[]", "components" => components },
          { "name" => "flag", "type" => "bool" },
        ],
      }
      expect(Abi::Function.type(input)).to eq("((uint256,string)[],bool)")
    end

    it "parses inline tuple member names" do
      type = Abi::Type.parse("tuple(uint256 amount, string memo)")
      expect(type.to_s).to eq("(uint256,string)")
      expect(type.components.map(&:name)).to eq(%w[amount memo])
    end

    it "compares types including components" do
      expect(Abi::Type.parse("(uint256)") == Abi::Type.parse("(uint256)")).to be(true)
      expect(Abi::Type.parse("(uint256)") == Abi::Type.parse("(string)")).to be(false)
      expect(Abi::Type.parse("tuple") == Abi::Type.parse("uint256")).to be(false)
    end
  end

  describe "tuple arrays in the standard encoder" do
    let(:values) { [[1, "a"], [2, "b"]] }

    # ethers: abi.encode(["(uint256,string)[]"], [[[1,"a"],[2,"b"]]])
    let(:dynamic_hex) do
      "0000000000000000000000000000000000000000000000000000000000000020" \
        "0000000000000000000000000000000000000000000000000000000000000002" \
        "0000000000000000000000000000000000000000000000000000000000000040" \
        "00000000000000000000000000000000000000000000000000000000000000c0" \
        "0000000000000000000000000000000000000000000000000000000000000001" \
        "0000000000000000000000000000000000000000000000000000000000000040" \
        "0000000000000000000000000000000000000000000000000000000000000001" \
        "6100000000000000000000000000000000000000000000000000000000000000" \
        "0000000000000000000000000000000000000000000000000000000000000002" \
        "0000000000000000000000000000000000000000000000000000000000000040" \
        "0000000000000000000000000000000000000000000000000000000000000001" \
        "6200000000000000000000000000000000000000000000000000000000000000"
    end

    # ethers: abi.encode(["(uint256,string)[2]"], [[[1,"a"],[2,"b"]]])
    let(:static_hex) do
      "0000000000000000000000000000000000000000000000000000000000000020" \
        "0000000000000000000000000000000000000000000000000000000000000040" \
        "00000000000000000000000000000000000000000000000000000000000000c0" \
        "0000000000000000000000000000000000000000000000000000000000000001" \
        "0000000000000000000000000000000000000000000000000000000000000040" \
        "0000000000000000000000000000000000000000000000000000000000000001" \
        "6100000000000000000000000000000000000000000000000000000000000000" \
        "0000000000000000000000000000000000000000000000000000000000000002" \
        "0000000000000000000000000000000000000000000000000000000000000040" \
        "0000000000000000000000000000000000000000000000000000000000000001" \
        "6200000000000000000000000000000000000000000000000000000000000000"
    end

    it "encodes dynamic tuple arrays" do
      expect(Util.bin_to_hex(Abi.encode(["(uint256,string)[]"], [values]))).to eq(dynamic_hex)
      expect(Abi.decode(["(uint256,string)[]"], dynamic_hex)).to eq([values])
    end

    it "encodes static tuple arrays" do
      expect(Util.bin_to_hex(Abi.encode(["(uint256,string)[2]"], [values]))).to eq(static_hex)
      expect(Abi.decode(["(uint256,string)[2]"], static_hex)).to eq([values])
    end
  end

  describe "single scalar arguments" do
    it "accepts a bare type string for decode and packed encode" do
      expect(Abi.decode("uint256", Util.zpad_int(5))).to eq([5])
      expect(Util.bin_to_hex(Abi.solidity_packed("uint8", 5))).to eq("05")
    end
  end

  describe "no-argument calls" do
    it "emits only the selector" do
      function = Contract::Function.new({
        "name" => "g",
        "constant" => false,
        "inputs" => [],
        "outputs" => [],
      })
      # ethers: iface.encodeFunctionData("g")
      expect(function.encode_call).to eq("0xe2179b8e")
    end
  end

  describe "integer and address decoding" do
    it "masks dirty high bits like ethers" do
      # ethers: abi.decode(["uint8"], 0xff...) == [255]
      expect(Abi.decode(["uint8"], "ff" * 32)).to eq([255])
      expect(Abi.decode(["uint64"], "ff" * 32)).to eq([2 ** 64 - 1])
      # ethers: abi.decode(["int8"], 0xff...) == [-1]
      expect(Abi.decode(["int8"], "ff" * 32)).to eq([-1])
      expect(Abi.decode(["int64"], "ff" * 32)).to eq([-1])
      # ethers: abi.decode(["int24"], 0x00...7fffff) == [8388607]
      expect(Abi.decode(["int24"], "00" * 29 + "7fffff")).to eq([8_388_607])
    end

    it "rejects malformed address words" do
      dirty = "ff" * 12 + "11" * 20
      expect { Abi.decode(["address"], dirty) }.to raise_error(Abi::DecodingError)
      expect(Abi.decode(["address"], "00" * 12 + "11" * 20)).to eq(["0x" + "11" * 20])
    end
  end

  describe "decoding bounds" do
    it "tolerates trailing data beyond a dynamic object" do
      # ethers: abi.decode(["bytes"], offset 0x20, length 1, payload 0x41, 64 trailing bytes) == ["0x41"]
      data = Util.zpad_int(0x20) + Util.zpad_int(1) + "\x41".b + ("\x00".b * 31) + ("\xff".b * 32)
      expect(Abi.decode(["bytes"], data)).to eq(["\x41".b])
      expect(Abi.decode(["uint256"], Util.zpad_int(1) + "\xff".b * 32)).to eq([1])
    end

    it "raises DecodingError instead of returning short data" do
      expect { Abi.decode(["uint256"], "01") }.to raise_error(Abi::DecodingError)
      expect { Abi.decode(["uint256"], "") }.to raise_error(Abi::DecodingError)
      expect { Abi.decode(["bytes"], Util.zpad_int(0x20) + Util.zpad_int(5) + "\x41".b) }.to raise_error(Abi::DecodingError)
    end

    it "rejects out-of-bounds dynamic offsets" do
      data = Util.zpad_int(0x1000) + ("\x00".b * 32)
      expect { Abi.decode(["bytes"], data) }.to raise_error(Abi::DecodingError)
    end

    it "decodes overlapping offsets as the shared region, like ethers" do
      data = Util.zpad_int(0x40) + Util.zpad_int(0x40) + Util.zpad_int(1) + "\x41".b + ("\x00".b * 31)
      expect(Abi.decode(["bytes", "bytes"], data)).to eq(["\x41".b, "\x41".b])
    end

    it "decodes shared and reversed offsets inside arrays and tuples like ethers" do
      # ethers decodes both elements of a shared offset from the same region
      shared_array = Util.zpad_int(0x20) + Util.zpad_int(2) + Util.zpad_int(0x40) + Util.zpad_int(0x40) +
                     Util.zpad_int(1) + "\x41".b + ("\x00".b * 31)
      expect(Abi.decode(["bytes[]"], shared_array)).to eq([["\x41".b, "\x41".b]])

      # ethers sorts offsets, so a reversed pair still yields the right values
      reversed_tuple = Util.zpad_int(0x20) + Util.zpad_int(0x80) + Util.zpad_int(0x40) +
                       Util.zpad_int(1) + "\x41".b + ("\x00".b * 31) +
                       Util.zpad_int(1) + "\x42".b + ("\x00".b * 31)
      expect(Abi.decode(["(bytes,bytes)"], reversed_tuple)).to eq([["\x42".b, "\x41".b]])
    end

    it "accepts an empty type list" do
      expect(Abi.decode([], "")).to eq([])
      expect(Abi.decode([], "ff" * 32)).to eq([])
    end
  end

  describe "encoder validation" do
    it "accepts bool inputs 0 and 1" do
      expect(Abi.encode(["bool"], [1])).to eq(Util.zpad_int(1))
      expect(Abi.encode(["bool"], [0])).to eq(Util.zpad_int(0))
      expect { Abi.encode(["bool"], [2]) }.to raise_error(Abi::EncodingError)
    end

    it "treats decimal integer strings as decimal and rejects fractions" do
      expect(Abi.encode(["uint256"], ["012"])).to eq(Util.zpad_int(12))
      expect(Abi.encode(["int256"], ["-0x10"])).to eq(Util.zpad_int(-16 % 2 ** 256))
      expect { Abi.encode(["uint256"], ["1.5"]) }.to raise_error(Abi::ValueOutOfBounds)
      expect { Abi.encode(["uint256"], [1.5]) }.to raise_error(Abi::ValueOutOfBounds)
    end

    it "bounds address and hash inputs" do
      expect { Abi.encode(["address"], [2 ** 160]) }.to raise_error(Abi::ValueOutOfBounds)
      expect(Abi.encode(["address"], ["0X" + "11" * 20])).to eq(Util.zpad("11".hex.chr * 20, 32))
      expect { Abi.encode(["address"], ["zz" * 20]) }.to raise_error(Abi::EncodingError)
      expect { Abi.encode(["address"], ["11" * 19]) }.to raise_error(Abi::EncodingError)
      expect { Abi.encode(["hash20"], [2 ** 160]) }.to raise_error(Abi::ValueOutOfBounds)
    end
  end

  describe "packed encoding" do
    it "pads array elements to full words, like Solidity and ethers" do
      word = ->(n) { n.to_s(16).rjust(64, "0") }
      expect(Util.bin_to_hex(Abi.solidity_packed(["uint8[2]"], [[1, 2]]))).to eq(word[1] + word[2])
      expect(Util.bin_to_hex(Abi.solidity_packed(["uint8[]"], [[1, 2, 3]]))).to eq(word[1] + word[2] + word[3])
      expect(Util.bin_to_hex(Abi.solidity_packed(["bool[2]"], [[true, false]]))).to eq(word[1] + word[0])
      expect(Util.bin_to_hex(Abi.solidity_packed(["int8[2]"], [[-1, 1]]))).to eq("ff" * 32 + word[1])
      expect(Util.bin_to_hex(Abi.solidity_packed(["uint16[][]"], [[[1, 2], [3]]]))).to eq(word[1] + word[2] + word[3])
      expect(Util.bin_to_hex(Abi.solidity_packed(["address[2]"], [[
        "0x1111111111111111111111111111111111111111",
        "0x2222222222222222222222222222222222222222",
      ]]))).to eq("00" * 12 + "11" * 20 + "00" * 12 + "22" * 20)
    end

    it "keeps scalar values unpadded" do
      expect(Util.bin_to_hex(Abi.solidity_packed(["int16"], [-1]))).to eq("ffff")
      expect(Util.bin_to_hex(Abi.solidity_packed(["int8"], [-1]))).to eq("ff")
      expect(Util.bin_to_hex(Abi.solidity_packed(["uint256"], [1]))).to eq(Util.zpad_int(1).unpack1("H*"))
      expect(Util.bin_to_hex(Abi.solidity_packed(["bytes4"], ["0x41424344"]))).to eq("41424344")
      expect(Util.bin_to_hex(Abi.solidity_packed(["bytes"], ["0x4142"]))).to eq("4142")
      expect(Abi.solidity_packed(["string"], ["0x41"])).to eq("0x41")
    end

    it "checks integer widths" do
      expect { Abi.solidity_packed(["uint8"], [300]) }.to raise_error(Abi::ValueOutOfBounds)
      expect { Abi.solidity_packed(["int8"], [-129]) }.to raise_error(Abi::ValueOutOfBounds)
      expect { Abi.solidity_packed(["uint8"], [-1]) }.to raise_error(Abi::ValueOutOfBounds)
    end

    it "accepts parsed types and aliases" do
      expect(Util.bin_to_hex(Abi.solidity_packed([Abi::Type.parse("uint8")], [1]))).to eq("01")
      expect(Util.bin_to_hex(Abi.solidity_packed(["uint"], [17]))).to eq(Util.zpad_int(17).unpack1("H*"))
    end

    it "packs tuples recursively" do
      expect(Util.bin_to_hex(Abi.solidity_packed(["tuple(uint256,address)"], [[
        98_765,
        "0x32Be343B94f860124dC4fEe278FDCBD38C102D88",
      ]]))).to eq("00" * 29 + "0181cd" + "32be343b94f860124dc4fee278fdcbd38c102d88")
    end
  end

  describe "indexed event parameters" do
    let(:input) do
      {
        "anonymous" => false,
        "name" => "D",
        "type" => "event",
        "inputs" => [
          { "indexed" => true, "name" => "a", "type" => "uint256" },
          { "indexed" => true, "name" => "b", "type" => "string" },
          { "indexed" => false, "name" => "s", "type" => "string" },
        ],
      }
    end

    it "returns the raw topic hash for indexed dynamic values" do
      # ethers: iface.encodeEventLog("D", [7, "hello", "world"])
      topics = [
        "0x31b32832541e77d009056b35bf9050cad10f02c7af4e945c4c4f853d8e47d045",
        "0x" + "00" * 31 + "07",
        "0x1c8aff950685c2ed4bc3174f3472287b56d9517b9c948127319a09a7a36deac8",
      ]
      data = "0x" + Util.bin_to_hex(
        Util.zpad_int(0x20) + Util.zpad_int(5) + "world" + "00" * 27
      )
      args, kwargs = Abi::Event.decode_log(input["inputs"], data, topics, false)
      expect(args[0]).to eq(7)
      expect(args[1]).to eq("0x1c8aff950685c2ed4bc3174f3472287b56d9517b9c948127319a09a7a36deac8")
      expect(args[2]).to eq("world")
      expect(kwargs[:b]).to eq(args[1])
    end

    it "raises when topics are missing" do
      expect do
        Abi::Event.decode_log(input["inputs"], "0x", ["0x" + "00" * 32], false)
      end.to raise_error(Abi::DecodingError)
    end
  end

  describe "tuple interfaces" do
    let(:abi) do
      JSON.parse(File.read(File.expand_path("../../fixtures/abi/iface.json", __dir__)))
    end

    it "matches ethers selectors and calldata for tuple and nested tuple arrays" do
      # ethers v6.17.0: iface.encodeFunctionData(name, args)
      oracle = JSON.parse(File.read(File.expand_path("../../fixtures/abi/iface_oracle.json", __dir__)))
      calls = {
        "f" => [[[1, "a"], [2, "bb"]]],
        "g" => [],
        "h" => [5, ["0x32Be343B94f860124dC4fEe278FDCBD38C102D88", "0x0102"], ["x", "yy"], true],
        "nested" => [[[[[1, -2], "0x" + "ab" * 32], [[3, -4], "0x" + "cd" * 32]]]],
        "over" => ["hello", "0x010203", [[1], [2, 3], []], "0x1111111111111111111111111111111111111111"],
      }
      abi.each do |entry|
        function = Eth::Contract::Function.new(entry)
        expected = oracle.fetch(entry["name"])
        expect(Util.prefix_hex(function.signature)).to eq(expected.fetch("selector"))
        expect(function.function_string).to eq(expected.fetch("signature"))
        expect(function.encode_call(*calls.fetch(entry["name"]))).to eq(expected.fetch("calldata"))
      end
    end

    it "exposes tuple ABIs through Contract wrappers without solc" do
      contract = Eth::Contract.from_abi(
        abi: JSON.parse(File.read(File.expand_path("../../fixtures/abi/iface.json", __dir__))),
        address: "0x1111111111111111111111111111111111111111",
        name: "Probe",
      )
      oracle = JSON.parse(File.read(File.expand_path("../../fixtures/abi/iface_oracle.json", __dir__)))

      over = contract.functions.find { |function| function.name == "over" }
      args = ["hello", "0x010203", [[1], [2, 3], []], "0x1111111111111111111111111111111111111111"]
      expect(over.encode_call(*args)).to eq(oracle.fetch("over").fetch("calldata"))

      event = Eth::Contract::Event.new(
        "name" => "D",
        "anonymous" => false,
        "inputs" => [
          { "name" => "n", "type" => "uint256", "indexed" => true },
          { "name" => "s", "type" => "string", "indexed" => true },
          { "name" => "b", "type" => "string", "indexed" => false },
        ],
      )
      # ethers: iface.encodeEventLog("D", [7, "hello", "world"])
      topics = [
        "0x31b32832541e77d009056b35bf9050cad10f02c7af4e945c4c4f853d8e47d045",
        "0x" + "00" * 31 + "07",
        "0x1c8aff950685c2ed4bc3174f3472287b56d9517b9c948127319a09a7a36deac8",
      ]
      data = "0x" + Util.bin_to_hex(Util.zpad_int(0x20) + Util.zpad_int(5) + "world" + "00" * 27)
      expect(event.decode_params(topics, data)).to eq(
        "n" => 7,
        "s" => "0x1c8aff950685c2ed4bc3174f3472287b56d9517b9c948127319a09a7a36deac8",
        "b" => "world",
      )
      expect(Util.prefix_hex(event.signature)).to eq("0x31b32832541e77d009056b35bf9050cad10f02c7af4e945c4c4f853d8e47d045")

      error = Eth::Contract::Error.new(
        "name" => "E",
        "inputs" => [{ "name" => "t", "type" => "tuple[]", "components" => [
          { "name" => "x", "type" => "uint256" },
          { "name" => "s", "type" => "string" },
        ] }],
      )
      expect(error.signature).to eq("0x47dd1af9")
      encoded = Util.bin_to_hex(Abi.encode(error.inputs.map(&:parsed_type), [[[1, "a"], [2, "b"]]]))
      expect(error.decode("0x47dd1af9" + encoded)).to eq([[[1, "a"], [2, "b"]]])
    end

    it "round-trips ethers calldata through Abi::Function.decode" do
      oracle = JSON.parse(File.read(File.expand_path("../../fixtures/abi/iface_oracle.json", __dir__)))
      abi.each do |entry|
        call = Abi::Function.decode([entry], oracle.fetch(entry["name"]).fetch("calldata"))
        expect(call.name).to eq(entry["name"])
        expect(call.args.size).to eq(entry.fetch("inputs").size)
      end
    end
  end

  describe "known deviations" do
    it "keeps lenient short bytesN padding in the standard encoder" do
      # ethers rejects the short hex form for bytesN; this library pads it
      expect(Abi.encode(["bytes4"], ["0x80ac58cd"])).to eq("\x80\xACX\xCD" + "\x00" * 28)
    end

    it "keeps strict boolean decoding" do
      # geth rejects malformed bool words; ethers reads any non-zero word as true
      expect { Abi.decode(["bool"], Util.zpad_int(2)) }.to raise_error(Abi::DecodingError)
    end

    it "keeps unprefixed-hex auto-detection in Abi.decode" do
      # ethers requires a 0x prefix; this library accepts unprefixed hex
      expect(Abi.decode(["uint256"], "00" * 31 + "01")).to eq([1])
    end
  end
end
