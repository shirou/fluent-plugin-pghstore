require 'pg'
require 'fluent/plugin/output'

class Fluent::Plugin::PgHStoreOutput < Fluent::Plugin::Output
  Fluent::Plugin.register_output('pghstore', self)

  helpers :compat_parameters

  DEFAULT_BUFFER_TYPE = "memory"

  config_param :database, :string
  config_param :table, :string, :default => 'fluentd_store'
  config_param :host, :string, :default => 'localhost'
  config_param :port, :integer, :default => 5432
  config_param :user, :string, :default => nil
  config_param :password, :string, :default => nil, :secret => true

  config_param :table_option, :string, :default => nil

  config_section :buffer do
    config_set_default :@type, DEFAULT_BUFFER_TYPE
    config_set_default :chunk_keys, ['tag']
  end

  def initialize
    super
    @conn = nil
  end

  def configure(conf)
    compat_parameters_convert(conf, :buffer)
    super
    raise Fluent::ConfigError, "'tag' in chunk_keys is required." if not @chunk_key_tag
  end

  def start
    super

    create_table(@table) unless table_exists?(@table)
  end

  def shutdown
    super

    if @conn != nil and @conn.finished?() == false
      conn.close()
    end
  end

  def format(tag, time, record)
    [time, record].to_msgpack
  end

  def formatted_to_msgpack_binary
    true
  end

  def write(chunk)
    conn = get_connection()
    return if conn == nil  # TODO: chunk will be dropped. should retry?

    tag = chunk.metadata.tag
    chunk.msgpack_each {|(time_str, record)|
      begin
        sql, params = generate_sql(tag, time_str, record)
        conn.exec_params(sql, params)
      rescue PG::Error => e
        log.error "PG::Error: " + e.message  # dropped if error
      rescue ArgumentError, EncodingError => e
        # e.g. a NUL byte or an invalid byte sequence in the record
        log.error "record dropped: #{e.class}: #{e.message}"
      end
    }

    conn.close()
  end

  # for tests.
  def table_schema(tablename)
    sql =<<"SQL"
CREATE TABLE #{tablename} (
  tag TEXT[],
  time TIMESTAMP WITH TIME ZONE,
  record HSTORE
);
SQL
    sql
  end

  private

  # Returns the INSERT statement and its bind parameters. Every value that
  # comes from an event (the tag, the time and the record) is passed as a
  # bind parameter and never interpolated into the SQL text.
  def generate_sql(tag, time, record)
    tag_list = tag.split(".")
    params = tag_list.dup
    tag_placeholders = (1..tag_list.size).map {|i| "$#{i}" }

    time_index = params.size + 1
    params.push(Time.at(time).to_s)

    record_index = params.size + 1
    params.push(hstore_literal(record))

    sql =<<"SQL"
INSERT INTO #{@table} (tag, time, record) VALUES
(ARRAY[#{tag_placeholders.join(",")}]::TEXT[], $#{time_index}::TIMESTAMP WITH TIME ZONE, $#{record_index}::HSTORE)
SQL

    return sql, params
  end

  # Builds the hstore text representation of record. Inside a double-quoted
  # hstore key or value, a backslash escapes the next character, so both
  # backslashes and double quotes must be escaped.
  def hstore_literal(record)
    record.map {|(key, value)|
      "#{hstore_quote(key)}=>#{hstore_quote(value)}"
    }.join(",")
  end

  def hstore_quote(value)
    '"' + value.to_s.gsub(/["\\]/) {|c| "\\" + c } + '"'
  end

  def get_connection()
    if @conn != nil and @conn.finished?() == false
        return @conn  # connection is alived
    end

    begin
      if @user
        @conn = PG.connect(:dbname => @database, :host => @host, :port => @port,
                           :user => @user, :password => @password)
      else
        @conn = PG.connect(:dbname => @database, :host => @host, :port => @port)
      end
    rescue PG::Error => e
      log.error "Error: could not connect database:" + @database
      return nil
    end

    return @conn

  end

  def table_exists?(table)
    sql = "SELECT COUNT(*) FROM pg_tables WHERE tablename = $1"
    conn = get_connection()
    raise "Could not connect the database at startup. abort." if conn == nil
    res = conn.exec_params(sql, [table])
    conn.close
    if res[0]["count"] == "1"
      return true
    else
      return false
    end
  end

  def create_table(tablename)
    sql = table_schema(tablename)

    sql += @table_option if @table_option

    conn = get_connection()
    raise "Could not connect the database at create_table. abort." if conn == nil

    begin
      conn.exec(sql)
    rescue PG::Error => e
      log.error "Error at create_table:" + e.message
      log.error "SQL:" + sql
    end
    conn.close

    log.warn "table #{tablename} was not exist. created it."
  end

end
