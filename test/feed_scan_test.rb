# frozen_string_literal: true

require 'test_helper'

describe EventStreamParser::Parser do
  it 'keeps delimiter scan work linear across incomplete chunks' do
    work = [32, 128].map do |count|
      parser = EventStreamParser::Parser.new
      scanned_bytes(parser) { count.times { parser.feed('x' * 1024) } }
    end

    parser = EventStreamParser::Parser.new
    assert_operator(scanned_bytes(parser) { parser.feed("x\n") }, :>, 0)
    # Chunks without a line end are not searched, so both counts are 0. Searching
    # the whole buffer again for each chunk would make the second about 16 times the first.
    assert_operator work.last, :<=, work.first * 4
  end

  it 'keeps delimiter scan work linear in the lines of one chunk' do
    work = [1_000, 4_000].map do |count|
      parser = EventStreamParser::Parser.new
      scanned_bytes(parser) { parser.feed("data: x\n\n" * count) { nil } }
    end

    assert_operator work.first, :>, 0
    assert_operator work.last, :<=, work.first * 4
  end

  it 'keeps buffer work linear in the lines of one chunk' do
    work = [1_000, 4_000].map do |count|
      parser = EventStreamParser::Parser.new
      events = 0
      bytes = buffer_work(parser) { parser.feed("data: x\n\n" * count) { events += 1 } }
      assert_equal count, events
      bytes
    end

    assert_operator work.first, :>, 0
    assert_operator work.last, :<=, work.first * 4
  end

  it 'continues after the last processed line when the block feeds more data' do
    parser = EventStreamParser::Parser.new
    events = []
    more = ["ur\r\r"]
    # After a CR, the nested call looks for the LF of a split CRLF at the front
    # of the buffer, so the processed blank line must not be there to match.
    # The nested call stops at its first event; the outer call takes the rest.
    parser.feed("\ndata: one\r\rdata: two\r\rdata: three\r\rdata: fo") do |*event|
      events << event
      assert_operator events.size, :<=, 4, 'an event was processed again'
      parser.feed(more.shift.to_s) do |*nested|
        events << nested
        break
      end
    end

    assert_equal(%w[one two three four].map { |data| ['', data, '', nil] }, events)
  end

  it 'parses the same events with whole, fixed and random chunks' do
    input = "retry: 250\r\nid: first\r\nevent: update\r\ndata: coffee\r\ndata: tea\r\n\r\n" \
            "data: second\n\nid: next\rdata: third\r\rdata: final\n\n"
    expected = [
      ['update', "coffee\ntea", 'first', 250],
      ['', 'second', 'first', 250],
      ['', 'third', 'next', 250],
      ['', 'final', 'next', 250]
    ]

    assert_equal expected, parse_chunks([input])
    (1..16).each do |size|
      chunks = input.bytes.each_slice(size).map { |bytes| bytes.pack('C*') }
      assert_equal expected, parse_chunks(chunks)
    end

    random = Random.new(1234)
    20.times do
      offset = 0
      chunks = []
      while offset < input.bytesize
        chunk = input.byteslice(offset, random.rand(1..19))
        chunks << chunk
        offset += chunk.bytesize
      end
      assert_equal expected, parse_chunks(chunks)
    end
  end

  it 'handles split CRLF with empty chunks between its bytes' do
    chunks = ["data: hello\r", '', '', "\n", '', "event: greeting\r", '', "\n\r", '', "\n"]

    assert_equal [['greeting', 'hello', '', nil]], parse_chunks(chunks)
  end

  it 'keeps an LF that follows a CRLF split across chunks' do
    assert_equal [['', 'a', '', nil]], parse_chunks(["data: a\r", "\n", "\n"])
  end

  it 'processes a lone CR at the end of a chunk immediately' do
    parser = EventStreamParser::Parser.new
    events = []
    callback = proc { |*event| events << event }

    parser.feed("data: first\r", &callback)
    assert_empty events
    parser.feed("\r", &callback)
    assert_equal [['', 'first', '', nil]], events
    parser.feed('', &callback)
    parser.feed("data: second\r\r", &callback)
    assert_equal [['', 'first', '', nil], ['', 'second', '', nil]], events
  end

  it 'preserves UTF-8 data and leaves frozen chunks unchanged' do
    chunks = ['data: café', ' and 茶', "\n\n"]
    original = chunks.map(&:dup)

    events = parse_chunks(chunks)

    assert_equal [['', 'café and 茶', '', nil]], events
    assert_equal Encoding::UTF_8, events.first[1].encoding
    assert_equal original, chunks

    mutable_chunks = ['data: hello'.b, ''.encode(Encoding::UTF_16LE), "\n\n".b]
    encodings = mutable_chunks.map(&:encoding)
    parse_chunks(mutable_chunks)
    assert_equal encodings, mutable_chunks.map(&:encoding)
  end

  it 'handles binary chunks split inside multibyte characters' do
    input = "data: café and 茶\r\n\r\n".b
    chunks = input.bytes.map { |byte| byte.chr.freeze }
    events = parse_chunks(chunks)

    assert_equal [['', 'café and 茶'.b, '', nil]], events
    assert_equal Encoding::ASCII_8BIT, events.first[1].encoding
  end

  it 'finishes a long line and retains the next incomplete line' do
    chunks = ['data: ', 'a' * 4096, 'b' * 4096, "\n\ndata: ", 'c' * 4096, "\r\n\r\n"]

    assert_equal [['', "#{'a' * 4096}#{'b' * 4096}", '', nil], ['', 'c' * 4096, '', nil]], parse_chunks(chunks)
  end

  it 'resumes buffered events after a callback breaks' do
    ['', 'tail'].each do |chunk|
      parser = EventStreamParser::Parser.new
      events = []
      result = parser.feed("data: first\n\ndata: second\n\n") do |*event|
        events << event
        break :paused
      end

      assert_equal :paused, result
      parser.feed(chunk) { |*event| events << event }
      assert_equal [['', 'first', '', nil], ['', 'second', '', nil]], events
    end
  end

  it 'resumes buffered events after a callback raises' do
    ['', 'tail'].each do |chunk|
      parser = EventStreamParser::Parser.new
      events = []
      assert_raises(RuntimeError) do
        parser.feed("data: first\n\ndata: second\n\n") do |*event|
          events << event
          raise 'stop'
        end
      end

      parser.feed(chunk) { |*event| events << event }
      assert_equal [['', 'first', '', nil], ['', 'second', '', nil]], events
    end
  end

  it 'preserves incomplete UTF-8 errors and resumes after the character is completed' do
    parser = EventStreamParser::Parser.new
    events = []
    incomplete = [0xc3].pack('C*').force_encoding(Encoding::UTF_8)
    completion = [0xa9, 10, 10].pack('C*').force_encoding(Encoding::UTF_8)
    parser.feed('data: caf')

    assert_raises(ArgumentError) { parser.feed(incomplete) }
    assert_raises(ArgumentError) { parser.feed('') }
    parser.feed(completion) { |*event| events << event }

    assert_equal [['', 'café', '', nil]], events
    assert_equal Encoding::UTF_8, events.first[1].encoding
  end

  it 'uses the buffer encoding when an empty chunk has a different encoding' do
    chunks = ['data: hello', ''.encode(Encoding::UTF_16LE), "\n\n"]

    assert_equal [['', 'hello', '', nil]], parse_chunks(chunks)
  end

  it 'ends lines at CRLF, a lone CR and a lone LF, wherever chunks split them' do
    input = "data: a\r\n\ndata: b\n\rdata: c\r\r\ndata: d\n\r\n\n"
    expected = [['', 'a', '', nil], ['', 'b', '', nil], ['', 'c', '', nil], ['', 'd', '', nil]]

    assert_equal expected, parse_chunks([input])
    (0..input.bytesize).each do |split|
      assert_equal expected, parse_chunks([input.byteslice(0, split), input.byteslice(split..-1)])
    end
  end

  it 'keeps binary bytes and NUL in lines of a binary stream' do
    chunks = ["data: \xFF\x00\xFE\r".b, "\ndata: \x80\r\r".b]

    events = parse_chunks(chunks)

    assert_equal [['', "\xFF\x00\xFE\n\x80".b, '', nil]], events
    assert_equal Encoding::ASCII_8BIT, events.first[1].encoding
  end

  it 'resumes at the right byte after multibyte lines when a callback breaks' do
    parser = EventStreamParser::Parser.new
    events = []
    parser.feed("data: café\r\n\ndata: 茶\r\rdata: ünï\n\n") do |*event|
      events << event
      break
    end
    parser.feed('') { |*event| events << event }

    assert_equal [['', 'café', '', nil], ['', '茶', '', nil], ['', 'ünï', '', nil]], events
  end

  it 'raises for a buffer whose encoding is not ASCII-compatible, as a regexp search does' do
    parser = EventStreamParser::Parser.new

    assert_raises(Encoding::CompatibilityError) { parser.feed("data: x\n\n".encode(Encoding::UTF_16LE)) }
    assert_raises(Encoding::CompatibilityError) { parser.feed('') }
  end

  it 'returns nil after normally completed feeds' do
    parser = EventStreamParser::Parser.new

    assert_nil parser.feed('data: hello')
    assert_nil(parser.feed("\n\n") { |_type, _data, _id, _time| nil })
    assert_nil parser.feed('')
  end

  def parse_chunks(chunks)
    parser = EventStreamParser::Parser.new
    events = []
    chunks.each { |chunk| parser.feed(chunk) { |*event| events << event } }
    events
  end

  # Sums the bytes that each search for a line end reads, up to the line end it
  # finds or to the end of the buffer.
  def scanned_bytes(parser)
    scanned = 0
    parser.define_singleton_method(:searchable_buffer) do
      buffer, encoding, feeds = super()
      buffer.define_singleton_method(:index) do |pattern, start|
        found = super(pattern, start)
        scanned += (found ? found + 1 : bytesize) - start
        found
      end
      [buffer, encoding, feeds]
    end
    yield
    scanned
  end

  # Sums the size of the parser's buffer at each method call on it, only while the block runs.
  def buffer_work(parser, &block)
    buffer = parser.instance_variable_get(:@buffer)
    work = Hash.new(0)
    trace = TracePoint.new(:c_call) { |call| work[call.self.equal?(buffer)] += buffer.bytesize }
    trace.enable(&block)
    work[true]
  end
end
