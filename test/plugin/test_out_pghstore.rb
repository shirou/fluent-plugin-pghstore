require 'helper'

class PGHStoreOutputTest < Test::Unit::TestCase
  include Fluent::Test::Helpers

  def setup
    Fluent::Test.setup
  end

  HOST = "localhost"
  PORT = 5432
  DATABASE = "postgres"
  TABLE = "testtable"
  MARKER_TABLE = "pghstore_injection_marker"
  USER = ENV["PSQL_USER"] || "testuser"
  PASSWORD = ENV["PSQL_PASSWORD"] || "testpassword"
  CONFIG = %[
    database #{DATABASE}
    table #{TABLE}
    user #{USER}
    password #{PASSWORD}
  ]

  def create_driver(conf = CONFIG)
    Fluent::Test::Driver::Output.new(Fluent::Plugin::PgHStoreOutput).configure(conf)
  end

  def test_configure
    d = create_driver

    assert_equal DATABASE, d.instance.database
    assert_equal HOST, d.instance.host
    assert_equal PORT, d.instance.port
    assert_equal USER, d.instance.user
    assert_equal PASSWORD, d.instance.password
  end

  def test_format
    d = create_driver
    with_connection(d) do |_conn|

      time = event_time("2011-01-02 13:14:15 UTC")
      d.run(default_tag: "test.input") do
        d.feed(time, {"a"=>1})
        d.feed(time, {"a"=>2})
      end
      formatted = d.formatted

      assert_equal [time, {"a"=>1}].to_msgpack, formatted[0]
      assert_equal [time, {"a"=>2}].to_msgpack, formatted[1]
    end
  end

  def test_write
    d = create_driver
    with_connection(d) do |conn|
      time = event_time("2011-01-02 13:14:15 UTC")
      d.run(default_tag: "test.input") do
        d.feed(time, {"a"=>1})
        d.feed(time, {"a"=>2})
      end

      wait_data(conn)

      res = conn.exec("select * from #{TABLE}")[0]
      assert_equal "{test,input}", res["tag"]
      assert_equal Time.at(time), Time.parse(res["time"])
      assert_equal "\"a\"=>\"1\"", res["record"]
    end
  end

  # The placeholders for time and record are numbered after the tag
  # elements, so use a tag whose element count differs from the other tests.
  def test_write_three_element_tag
    d = create_driver
    with_connection(d) do |conn|
      time = event_time("2011-01-02 13:14:15 UTC")
      d.run(default_tag: "app.api.access") do
        d.feed(time, {"a"=>1})
      end

      wait_data(conn)

      res = conn.exec("select * from #{TABLE}")[0]
      assert_equal "{app,api,access}", res["tag"]
      assert_equal Time.at(time), Time.parse(res["time"])
      assert_equal "\"a\"=>\"1\"", res["record"]
    end
  end

  def marker_table_exists?(conn)
    res = conn.exec_params("SELECT COUNT(*) FROM pg_tables WHERE tablename = $1", [MARKER_TABLE])
    res.getvalue(0, 0) == "1"
  end

  def test_write_record_value_is_not_injectable
    d = create_driver
    with_connection(d) do |conn|
      conn.exec("DROP TABLE IF EXISTS #{MARKER_TABLE}")
      payload = "x\", a=>\\'); CREATE TABLE #{MARKER_TABLE} (i int); --"
      time = event_time("2011-01-02 13:14:15 UTC")
      d.run(default_tag: "test.input") do
        d.feed(time, {"message" => payload})
      end

      wait_data(conn)

      assert_false marker_table_exists?(conn)
      res = conn.exec("SELECT record -> 'message' AS message, akeys(record) AS keys FROM #{TABLE}")[0]
      assert_equal payload, res["message"]
      assert_equal "{message}", res["keys"]
    end
  end

  def test_write_tag_is_not_injectable
    d = create_driver
    with_connection(d) do |conn|
      conn.exec("DROP TABLE IF EXISTS #{MARKER_TABLE}")
      tag = "app.x'], now(), ''); CREATE TABLE #{MARKER_TABLE} (i int); --"
      time = event_time("2011-01-02 13:14:15 UTC")
      d.run(default_tag: tag) do
        d.feed(time, {"a" => 1})
      end

      wait_data(conn)

      assert_false marker_table_exists?(conn)
      res = conn.exec("SELECT tag FROM #{TABLE}")[0]
      assert_equal tag.split("."), PG::TextDecoder::Array.new.decode(res["tag"])
    end
  end

  def test_write_round_trips_special_characters
    d = create_driver
    with_connection(d) do |conn|
      record = {
        "back\\slash" => "a\\b\\",
        "double\"quote" => "say \"hi\"",
        "single'quote" => "it's",
        "arrow=>key" => "x=>y, z",
      }
      time = event_time("2011-01-02 13:14:15 UTC")
      d.run(default_tag: "test.input") do
        d.feed(time, record)
      end

      wait_data(conn)

      res = conn.exec("SELECT hstore_to_array(record) AS kv FROM #{TABLE}")[0]
      kv = PG::TextDecoder::Array.new.decode(res["kv"])
      assert_equal record, Hash[*kv]
    end
  end

  def test_write_drops_only_invalid_records
    d = create_driver
    with_connection(d) do |conn|
      time = event_time("2011-01-02 13:14:15 UTC")
      d.run(default_tag: "test.input") do
        d.feed(time, {"a" => "nul\0byte"})
        d.feed(time, {"a" => "invalid\xff"})
        d.feed(time, {"a" => "valid"})
      end

      wait_data(conn)

      res = conn.exec("SELECT record -> 'a' AS a FROM #{TABLE}")
      assert_equal ["valid"], res.column_values(0)
      assert_equal 2, d.logs.count {|line| line.include?("record dropped: ArgumentError") }
    end
  end

  def ensure_connection
    conn = nil
    assert_nothing_raised do
      conn = PGconn.new(:dbname => DATABASE, :host => HOST, :port => PORT, :user => USER, :password => PASSWORD)
    end
    conn
  end

  def with_connection(driver, &block)
    conn = ensure_connection
    register_hstore(conn) rescue nil # suppress Exception
    create_test_table(driver, conn)
    begin
      block.call(conn)
    ensure
      drop_test_table(conn)
      conn.exec("DROP TABLE IF EXISTS #{MARKER_TABLE}")
      unregister_hstore(conn)
      conn.close
    end
  end

  def register_hstore(conn)
    conn.exec("CREATE EXTENSION hstore;")
  end

  def unregister_hstore(conn)
    conn.exec("DROP EXTENSION hstore;")
  end

  def create_test_table(driver, conn)
    conn.exec(driver.instance.table_schema("#{TABLE}"))
  end

  def drop_test_table(conn)
    conn.exec("DROP TABLE #{TABLE}")
  end

  def wait_data(conn)
    10.times do
      res = conn.exec "select count(*) from #{TABLE}"
      return if res.getvalue(0,0).to_i > 0
      sleep 0.2
    end
    raise "Inserting records have not been finished correctly"
  end
end
