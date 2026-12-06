# frozen_string_literal: true

# Copyright 2016-2021 The NATS Authors
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
# http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#

require_relative "parser"
require_relative "version"
require_relative "errors"
require_relative "msg"
require_relative "subscription"
require_relative "jetstream"

require "nats/nuid"
require "socket"
require "json"
require "monitor"
require "uri"
require "securerandom"
require "ipaddr"
require "concurrent"

begin
  require "openssl"
rescue LoadError
end

module NATS
  class << self
    # NATS.connect creates a connection to the NATS Server.
    # @param uri [String] URL endpoint of the NATS Server or cluster.
    # @param opts [Hash] Options to customize the NATS connection.
    # @return [NATS::Client]
    #
    # @example
    #   require 'nats'
    #   nc = NATS.connect("demo.nats.io")
    #   nc.publish("hello", "world")
    #   nc.close
    #
    def connect(uri = nil, opts = {})
      nc = NATS::Client.new
      nc.connect(uri, opts)

      nc
    end
  end

  # Status represents the different states from a NATS connection.
  # A client starts from the DISCONNECTED state to CONNECTING during
  # the initial connect, then CONNECTED.  If the connection is reset
  # then it goes from DISCONNECTED to RECONNECTING until it is back to
  # the CONNECTED state.  In case the client gives up reconnecting or
  # the connection is manually closed then it will reach the CLOSED
  # connection state after which it will not reconnect again.
  module Status
    # When the client is not actively connected.
    DISCONNECTED = 0

    # When the client is connected.
    CONNECTED = 1

    # When the client will no longer attempt to connect to a NATS Server.
    CLOSED = 2

    # When the client has disconnected and is attempting to reconnect.
    RECONNECTING = 3

    # When the client is attempting to connect to a NATS Server for the first time.
    CONNECTING = 4

    # When the client is draining a connection before closing.
    DRAINING_SUBS = 5
    DRAINING_PUBS = 6
  end

  # Fork Detection handling
  # Based from similar approach as mperham/connection_pool: https://github.com/mperham/connection_pool/pull/166
  if Process.respond_to?(:fork) && Process.respond_to?(:_fork) # MRI 3.1+
    module ForkTracker
      def _fork
        super.tap do |pid|
          Client.after_fork if pid.zero? # in the child process
        end
      end
    end
    Process.singleton_class.prepend(ForkTracker)
  end

  # Client creates a connection to the NATS Server.
  class Client
    include MonitorMixin
    include Status

    attr_reader :status, :server_info, :server_pool, :options, :stats, :uri, :subscription_executor, :reloader

    DEFAULT_PORT = {nats: 4222, ws: 80, wss: 443}.freeze
    DEFAULT_URI = "nats://localhost:#{DEFAULT_PORT[:nats]}".freeze

    CR_LF = "\r\n"
    CR_LF_SIZE = CR_LF.bytesize

    PING_REQUEST = "PING#{CR_LF}".freeze
    PONG_RESPONSE = "PONG#{CR_LF}".freeze

    NATS_HDR_LINE = "NATS/1.0#{CR_LF}".freeze
    STATUS_MSG_LEN = 3
    STATUS_HDR = "Status"
    DESC_HDR = "Description"
    NATS_HDR_LINE_SIZE = NATS_HDR_LINE.bytesize

    SUB_OP = "SUB"
    EMPTY_MSG = ""

    INSTANCES = ObjectSpace::WeakMap.new # tracks all alive client instances
    private_constant :INSTANCES

    class << self
      # Reloader should free resources managed by external framework
      # that were implicitly acquired in subscription callbacks.
      attr_writer :default_reloader

      def default_reloader
        @default_reloader ||= proc { |&block| block.call }.tap { |r| Ractor.make_shareable(r) if defined? Ractor }
      end

      # Re-establish connection in a new process after forking to start new threads.
      def after_fork
        INSTANCES.each do |client|
          next if client.closed?

          if client.options[:reconnect]
            was_connected = !client.disconnected?
            client.send(:close_connection, Status::DISCONNECTED, true)
            client.connect if was_connected
          else
            client.send(:err_cb_call, self, NATS::IO::ForkDetectedError, nil)
            client.close
          end
        rescue => e
          warn "nats: Error during handling after_fork callback: #{e}" # TODO: Report as async error via error callback?
        end
      end
    end

    def initialize(uri = nil, opts = {})
      super() # required to initialize monitor
      @initial_uri = uri
      @initial_options = opts

      # Read/Write IO
      @io = nil

      # Queues for coalescing writes of commands we need to send to server.
      @flush_queue = nil
      @pending_queue = nil

      # Parser with state
      @parser = NATS::Protocol::Parser.new(self)

      # Threads for both reading and flushing command
      @flusher_thread = nil
      @read_loop_thread = nil
      @ping_interval_thread = nil

      # Info that we get from the server
      @server_info = {}

      # URI from server to which we are currently connected
      @uri = nil
      @server_pool = []

      @status = nil

      # Subscriptions
      @subs = {}
      @ssid = 0

      # Ping interval
      @pings_outstanding = 0
      @pongs_received = 0
      @pongs = []
      @pongs.extend(MonitorMixin)

      # Accounting
      @pending_size = 0
      @stats = {
        in_msgs: 0,
        out_msgs: 0,
        in_bytes: 0,
        out_bytes: 0,
        reconnects: 0
      }

      # Sticky error
      @last_err = nil

      # Async callbacks, no ops by default.
      @err_cb = proc {}
      @close_cb = proc {}
      @disconnect_cb = proc {}
      @reconnect_cb = proc {}

      # Secure TLS options
      @tls = nil

      # The TLS name of the current server: the name its certificate is
      # verified against unless tls: {hostname:} is set, and the name a
      # discovered IP address it lists inherits.
      @hostname = nil

      # The discovered servers reported to on_error for having no such name.
      @without_tls_name = {}

      # Track whether connect has been already been called.
      @connect_called = false

      # Bumped by every close, so that a reconnect started earlier can tell
      # that the connection was closed meanwhile.
      @close_generation = 0

      # The thread whose close runs the disconnect and close callbacks.
      @close_callbacks_thread = nil

      # New style request/response implementation.
      @resp_sub = nil
      @resp_map = nil
      @resp_sub_prefix = nil
      @nuid = NATS::NUID.new

      # NKEYS
      @user_credentials = nil
      @nkeys_seed = nil
      @user_nkey_cb = nil
      @user_jwt_cb = nil
      @signature_cb = nil

      # Tokens
      @auth_token = nil

      @inbox_prefix = "_INBOX"

      # Draining
      @drain_t = nil

      # Service API
      @_services = nil

      # Prepare for calling connect or automatic delayed connection
      parse_and_validate_options if uri || opts.any?

      # Keep track of all client instances to handle them after process forking in Ruby 3.1+
      INSTANCES[self] = self if !defined?(Ractor) || Ractor.current == Ractor.main # Ractors doesn't work in forked processes

      @reloader = opts.fetch(:reloader, self.class.default_reloader)
    end

    # Prepare connecting to NATS, but postpone real connection until first usage.
    def connect(uri = nil, opts = {})
      if uri || opts.any?
        @initial_uri = uri
        @initial_options = opts
      end

      synchronize do
        # In case it has been connected already, then do not need to call this again.
        return if @connect_called
        @connect_called = true
      end

      parse_and_validate_options
      establish_connection!

      self
    end

    def force_reconnect
      synchronize do
        return true if reconnecting?

        if closed? || draining? || disconnected?
          raise NATS::IO::ConnectionClosedError
        end

        initiate_reconnect
        true
      end
    end

    private def parse_and_validate_options
      # Reset these in case we have reconnected via fork.
      @server_pool = []
      @without_tls_name = {}
      @resp_sub = nil
      @resp_map = nil
      @resp_sub_prefix = nil
      @nuid = NATS::NUID.new
      @stats = {
        in_msgs: 0,
        out_msgs: 0,
        in_bytes: 0,
        out_bytes: 0,
        reconnects: 0
      }
      @status = DISCONNECTED

      # Convert URI to string if needed.
      uri = @initial_uri.dup
      uri = uri.to_s if uri.is_a?(URI)

      opts = @initial_options.dup

      case uri
      when String
        # Initialize TLS defaults in case any url is using it.
        srvs = opts[:servers] = process_uri(uri)
        if srvs.any? { |u| %w[tls wss].include? u.scheme } && !opts[:tls]
          opts[:tls] = {context: tls_context}
        end
      when Hash
        opts = uri
      end

      opts[:verbose] = false if opts[:verbose].nil?
      opts[:pedantic] = false if opts[:pedantic].nil?
      opts[:reconnect] = true if opts[:reconnect].nil?
      opts[:old_style_request] = false if opts[:old_style_request].nil?
      opts[:ignore_discovered_urls] = false if opts[:ignore_discovered_urls].nil?
      opts[:reconnect_time_wait] = NATS::IO::RECONNECT_TIME_WAIT if opts[:reconnect_time_wait].nil?
      opts[:max_reconnect_attempts] = NATS::IO::MAX_RECONNECT_ATTEMPTS if opts[:max_reconnect_attempts].nil?
      opts[:ping_interval] = NATS::IO::DEFAULT_PING_INTERVAL if opts[:ping_interval].nil?
      opts[:max_outstanding_pings] = NATS::IO::DEFAULT_PING_MAX if opts[:max_outstanding_pings].nil?

      # Override with ENV
      opts[:verbose] = ENV["NATS_VERBOSE"].downcase == "true" unless ENV["NATS_VERBOSE"].nil?
      opts[:pedantic] = ENV["NATS_PEDANTIC"].downcase == "true" unless ENV["NATS_PEDANTIC"].nil?
      opts[:reconnect] = ENV["NATS_RECONNECT"].downcase == "true" unless ENV["NATS_RECONNECT"].nil?
      opts[:reconnect_time_wait] = ENV["NATS_RECONNECT_TIME_WAIT"].to_i unless ENV["NATS_RECONNECT_TIME_WAIT"].nil?
      opts[:ignore_discovered_urls] = ENV["NATS_IGNORE_DISCOVERED_URLS"].downcase == "true" unless ENV["NATS_IGNORE_DISCOVERED_URLS"].nil?
      opts[:max_reconnect_attempts] = ENV["NATS_MAX_RECONNECT_ATTEMPTS"].to_i unless ENV["NATS_MAX_RECONNECT_ATTEMPTS"].nil?
      opts[:ping_interval] = ENV["NATS_PING_INTERVAL"].to_i unless ENV["NATS_PING_INTERVAL"].nil?
      opts[:max_outstanding_pings] = ENV["NATS_MAX_OUTSTANDING_PINGS"].to_i unless ENV["NATS_MAX_OUTSTANDING_PINGS"].nil?
      opts[:connect_timeout] ||= NATS::IO::DEFAULT_CONNECT_TIMEOUT
      opts[:drain_timeout] ||= NATS::IO::DEFAULT_DRAIN_TIMEOUT
      opts[:close_timeout] ||= NATS::IO::DEFAULT_CLOSE_TIMEOUT
      @options = opts

      # Process servers in the NATS cluster and pick one to connect
      uris = opts[:servers] || [DEFAULT_URI]
      uris.shuffle! unless @options[:dont_randomize_servers]
      uris.each do |u|
        nats_uri = case u
        when URI
          u.dup
        else
          URI.parse(u)
        end
        # A configured server is verified against the host of its URL.
        @server_pool << {
          uri: nats_uri,
          hostname: nats_uri.hostname,
          tls_name: nats_uri.hostname
        }
      end

      # The pool drops a server after failed attempts. Listed again by a
      # server, a configured server is still verified against the host of
      # its URL.
      @configured_servers = @server_pool.map { |srv| [srv[:uri].hostname, srv[:uri].port] }

      if @options[:old_style_request]
        # Replace for this instance the implementation
        # of request to use the old_request style.
        class << self; alias_method :request, :old_request; end
      end

      # NKEYS
      @signature_cb ||= opts[:user_signature_cb]
      @user_jwt_cb ||= opts[:user_jwt_cb]
      @user_nkey_cb ||= opts[:user_nkey_cb]
      @user_credentials ||= opts[:user_credentials]
      @nkeys_seed ||= opts[:nkeys_seed]

      setup_nkeys_connect if @user_credentials || @nkeys_seed

      # Tokens, if set will take preference over the user@server uri token
      @auth_token ||= opts[:auth_token]

      # Check for TLS usage
      @tls = @options[:tls]

      @inbox_prefix = opts.fetch(:custom_inbox_prefix, @inbox_prefix)

      validate_settings!

      self
    end

    private def establish_connection!
      @ruby_pid = Process.pid # For fork detection

      srv = nil
      begin
        srv = select_next_server

        # Create TCP socket connection to NATS.
        @io = create_socket(srv)
        @io.connect

        # Capture state that we have had a TCP connection established against
        # this server and could potentially be used for reconnecting.
        srv[:was_connected] = true

        # Connection established and now in process of sending CONNECT to NATS
        @status = CONNECTING

        # Established TCP connection successfully so can start connect
        process_connect_init

        # Reset reconnection attempts if connection is valid
        srv[:reconnect_attempts] = 0
        srv[:auth_required] ||= true if @server_info[:auth_required]

        # Add back to rotation since successfully connected
        server_pool << srv
      rescue NATS::IO::NoServersError => e
        @disconnect_cb.call(e) if @disconnect_cb
        raise @last_err || e
      rescue => e
        # Capture sticky error
        synchronize do
          @last_err = e
          srv[:auth_required] ||= true if @server_info[:auth_required]
          server_pool << srv if can_reuse_server?(srv)
        end

        err_cb_call(self, e, nil) if @err_cb

        if should_not_reconnect?
          @disconnect_cb.call(e) if @disconnect_cb
          raise e
        end

        # Clean up any connecting state and close connection without
        # triggering the disconnection/closed callbacks.
        close_connection(DISCONNECTED, false)

        # Always sleep here to safe guard against errors before current[:was_connected]
        # is set for the first time.
        sleep @options[:reconnect_time_wait] if @options[:reconnect_time_wait]

        # Continue retrying until there are no options left in the server pool
        retry
      end

      # Initialize queues and loops for message dispatching and processing engine
      @flush_queue = SizedQueue.new(NATS::IO::MAX_FLUSH_KICK_SIZE)
      @pending_queue = SizedQueue.new(NATS::IO::MAX_PENDING_SIZE)
      @pings_outstanding = 0
      @pongs_received = 0
      @pending_size = 0

      # Server roundtrip went ok so consider to be connected at this point
      @status = CONNECTED

      # Connected to NATS so Ready to start parser loop, flusher and ping interval
      start_threads!

      self
    end

    def publish(subject, msg = EMPTY_MSG, opt_reply = nil, **options, &blk)
      raise NATS::IO::BadSubject if !subject || subject.empty?
      if options[:header]
        return publish_msg(NATS::Msg.new(subject: subject, data: msg, reply: opt_reply, header: options[:header]))
      end

      msg_size = msg.bytesize
      check_max_payload!(msg_size)

      # Accounting
      @stats[:out_msgs] += 1
      @stats[:out_bytes] += msg_size

      send_command("PUB #{subject} #{opt_reply} #{msg_size}\r\n#{msg}\r\n")
      @flush_queue << :pub if @flush_queue.empty?
    end

    # Publishes a NATS::Msg that may include headers.
    def publish_msg(msg)
      raise TypeError, "nats: expected NATS::Msg, got #{msg.class.name}" unless msg.is_a?(Msg)
      raise NATS::IO::BadSubject if !msg.subject || msg.subject.empty?

      msg.reply ||= "".dup
      msg.data ||= "".dup
      msg_size = msg.data.bytesize

      if msg.header
        hdr = "".dup
        hdr << NATS_HDR_LINE
        msg.header.each do |k, v|
          hdr << "#{k}: #{v}#{CR_LF}"
        end
        hdr << CR_LF
        hdr_len = hdr.bytesize
        total_size = msg_size + hdr_len
        check_max_payload!(total_size)

        # Accounting
        @stats[:out_msgs] += 1
        @stats[:out_bytes] += msg_size

        send_command("HPUB #{msg.subject} #{msg.reply} #{hdr_len} #{total_size}\r\n#{hdr}#{msg.data}\r\n")
      else
        check_max_payload!(msg_size)

        # Accounting
        @stats[:out_msgs] += 1
        @stats[:out_bytes] += msg_size

        send_command("PUB #{msg.subject} #{msg.reply} #{msg_size}\r\n#{msg.data}\r\n")
      end

      @flush_queue << :pub if @flush_queue.empty?
    end

    # Create subscription which is dispatched asynchronously
    # messages to a callback.
    def subscribe(subject, opts = {}, &callback)
      raise NATS::IO::ConnectionDrainingError.new("nats: connection draining") if draining?

      sid = nil
      sub = nil
      synchronize do
        sid = (@ssid += 1)
        sub = @subs[sid] = Subscription.new
        sub.nc = self
        sub.sid = sid
      end
      opts[:pending_msgs_limit] ||= NATS::IO::DEFAULT_SUB_PENDING_MSGS_LIMIT
      opts[:pending_bytes_limit] ||= NATS::IO::DEFAULT_SUB_PENDING_BYTES_LIMIT

      sub.subject = subject
      sub.callback = callback
      sub.received = 0
      sub.queue = opts[:queue] if opts[:queue]
      sub.max = opts[:max] if opts[:max]
      sub.pending_msgs_limit = opts[:pending_msgs_limit]
      sub.pending_bytes_limit = opts[:pending_bytes_limit]
      sub.pending_queue = SizedQueue.new(sub.pending_msgs_limit)
      sub.processing_concurrency = opts[:processing_concurrency] if opts.key?(:processing_concurrency)

      send_command("SUB #{subject} #{opts[:queue]} #{sid}#{CR_LF}")
      @flush_queue << :sub

      # Setup server support for auto-unsubscribe when receiving enough messages
      sub.unsubscribe(opts[:max]) if opts[:max]

      unless callback
        cond = sub.new_cond
        sub.wait_for_msgs_cond = cond
      end

      sub
    end

    # Sends a request using expecting a single response using a
    # single subscription per connection for receiving the responses.
    # It times out in case the request is not retrieved within the
    # specified deadline.
    # If given a callback, then the request happens asynchronously.
    def request(subject, payload = "", **opts, &blk)
      raise NATS::IO::BadSubject if !subject || subject.empty?

      # If a block was given then fallback to method using auto unsubscribe.
      return old_request(subject, payload, opts, &blk) if blk
      return old_request(subject, payload, opts) if opts[:old_style]

      if opts[:header]
        return request_msg(NATS::Msg.new(subject: subject, data: payload, header: opts[:header]), **opts)
      end

      token = nil
      inbox = nil
      future = nil
      response = nil
      timeout = opts[:timeout] ||= 0.5
      synchronize do
        start_resp_mux_sub! unless @resp_sub_prefix

        # Create token for this request.
        token = @nuid.next
        inbox = "#{@resp_sub_prefix}.#{token}"

        # Create the a future for the request that will
        # get signaled when it receives the request.
        future = @resp_sub.new_cond
        @resp_map[token][:future] = future
      end

      # Publish request and wait for reply.
      publish(subject, payload, inbox)
      begin
        MonotonicTime.with_nats_timeout(timeout) do
          @resp_sub.synchronize do
            future.wait(timeout)
          end
        end
      rescue NATS::Timeout => e
        synchronize { @resp_map.delete(token) }
        raise e
      end

      # Check if there is a response already.
      synchronize do
        result = @resp_map[token]
        response = result[:response]
        @resp_map.delete(token)
      end

      if response&.header
        status = response.header[STATUS_HDR]
        raise NATS::IO::NoRespondersError if status == "503"
      end

      response
    end

    # request_msg makes a NATS request using a NATS::Msg that may include headers.
    def request_msg(msg, **opts)
      raise TypeError, "nats: expected NATS::Msg, got #{msg.class.name}" unless msg.is_a?(Msg)
      raise NATS::IO::BadSubject if !msg.subject || msg.subject.empty?

      token = nil
      inbox = nil
      future = nil
      response = nil
      timeout = opts[:timeout] ||= 0.5
      synchronize do
        start_resp_mux_sub! unless @resp_sub_prefix

        # Create token for this request.
        token = @nuid.next
        inbox = "#{@resp_sub_prefix}.#{token}"

        # Create the a future for the request that will
        # get signaled when it receives the request.
        future = @resp_sub.new_cond
        @resp_map[token][:future] = future
      end
      msg.reply = inbox
      msg.data ||= ""
      msg.data.bytesize

      # Publish request and wait for reply.
      publish_msg(msg)
      begin
        MonotonicTime.with_nats_timeout(timeout) do
          @resp_sub.synchronize do
            future.wait(timeout)
          end
        end
      rescue NATS::Timeout => e
        synchronize { @resp_map.delete(token) }
        raise e
      end

      # Check if there is a response already.
      synchronize do
        result = @resp_map[token]
        response = result[:response]
        @resp_map.delete(token)
      end

      if response&.header
        status = response.header[STATUS_HDR]
        raise NATS::IO::NoRespondersError if status == "503"
      end

      response
    end

    # Sends a request creating an ephemeral subscription for the request,
    # expecting a single response or raising a timeout in case the request
    # is not retrieved within the specified deadline.
    # If given a callback, then the request happens asynchronously.
    def old_request(subject, payload, opts = {}, &blk)
      return unless subject
      inbox = new_inbox

      # If a callback was passed, then have it process
      # the messages asynchronously and return the sid.
      if blk
        opts[:max] ||= 1
        s = subscribe(inbox, opts) do |msg|
          case blk.arity
          when 0 then blk.call
          when 1 then blk.call(msg)
          when 2 then blk.call(msg.data, msg.reply)
          when 3 then blk.call(msg.data, msg.reply, msg.subject)
          else blk.call(msg.data, msg.reply, msg.subject, msg.header)
          end
        end
        publish(subject, payload, inbox)

        return s
      end

      # In case block was not given, handle synchronously
      # with a timeout and only allow a single response.
      timeout = opts[:timeout] ||= 0.5
      opts[:max] = 1

      sub = Subscription.new
      sub.subject = inbox
      sub.received = 0
      future = sub.new_cond
      sub.future = future
      sub.nc = self

      sid = nil
      synchronize do
        sid = (@ssid += 1)
        sub.sid = sid
        @subs[sid] = sub
      end

      send_command("SUB #{inbox} #{sid}#{CR_LF}")
      @flush_queue << :sub
      unsubscribe(sub, 1)

      sub.synchronize do
        # Publish the request and then wait for the response...
        publish(subject, payload, inbox)

        MonotonicTime.with_nats_timeout(timeout) do
          future.wait(timeout)
        end
      end
      response = sub.response

      if response&.header
        status = response.header[STATUS_HDR]
        raise NATS::IO::NoRespondersError if status == "503"
      end

      response
    end

    # Send a ping and wait for a pong back within a timeout.
    def flush(timeout = 10)
      # Schedule sending a PING, and block until we receive PONG back,
      # or raise a timeout in case the response is past the deadline.
      pong = @pongs.new_cond
      @pongs.synchronize do
        @pongs << pong

        # Flush once pong future has been prepared
        @pending_queue << PING_REQUEST
        @flush_queue << :ping
        MonotonicTime.with_nats_timeout(timeout) do
          pong.wait(timeout)
        end
      end
    end

    alias_method :servers, :server_pool

    # discovered_servers returns the NATS Servers that have been discovered
    # via INFO protocol updates.
    def discovered_servers
      servers.select { |s| s[:discovered] }
    end

    # Close connection to NATS, flushing in case connection is alive
    # and there are any pending messages, should not be used while
    # holding the lock.
    def close
      close_connection(CLOSED, true)
    end

    # new_inbox returns a unique inbox used for subscriptions.
    # @return [String]
    def new_inbox
      "#{@inbox_prefix}.#{@nuid.next}"
    end

    def connected_server
      connected? ? @uri : nil
    end

    def disconnected?
      !@status or @status == DISCONNECTED
    end

    def connected?
      @status == CONNECTED
    end

    def connecting?
      @status == CONNECTING
    end

    def reconnecting?
      @status == RECONNECTING
    end

    def closed?
      @status == CLOSED
    end

    def draining?
      if (@status == DRAINING_PUBS) || (@status == DRAINING_SUBS)
        return true
      end

      is_draining = false
      synchronize do
        is_draining = true if @drain_t
      end

      is_draining
    end

    def on_error(&callback)
      @err_cb = callback
    end

    def on_disconnect(&callback)
      @disconnect_cb = callback
    end

    def on_reconnect(&callback)
      @reconnect_cb = callback
    end

    def on_close(&callback)
      @close_cb = callback
    end

    def last_error
      synchronize do
        @last_err
      end
    end

    # drain will put a connection into a drain state. All subscriptions will
    # immediately be put into a drain state. Upon completion, the publishers
    # will be drained and can not publish any additional messages. Upon draining
    # of the publishers, the connection will be closed. Use the `on_close`
    # callback option to know when the connection has moved from draining to closed.
    def drain
      return if draining?
      # There is no connection to drain while reconnecting.
      return close if reconnecting?

      synchronize do
        @drain_t ||= Thread.new { do_drain }
      end
    end

    # Create a JetStream context.
    # @param opts [Hash] Options to customize the JetStream context.
    # @option params [String] :prefix JetStream API prefix to use for the requests.
    # @option params [String] :domain JetStream Domain to use for the requests.
    # @option params [Float] :timeout Default timeout to use for JS requests.
    # @return [NATS::JetStream]
    def jetstream(opts = {})
      ::NATS::JetStream.new(self, opts)
    end
    alias_method :JetStream, :jetstream
    alias_method :jsm, :jetstream

    def services
      synchronize { @_services ||= Services.new(self) }
    end

    private

    def validate_settings!
      raise(NATS::IO::ClientError, "custom inbox may not include '>'") if @inbox_prefix.include?(">")
      raise(NATS::IO::ClientError, "custom inbox may not include '*'") if @inbox_prefix.include?("*")
      raise(NATS::IO::ClientError, "custom inbox may not end in '.'") if @inbox_prefix.end_with?(".")
      raise(NATS::IO::ClientError, "custom inbox may not begin with '.'") if @inbox_prefix.start_with?(".")
    end

    # Takes an INFO from the server. Unless ignore_discovered_urls is set,
    # or discover is false, the servers it lists replace the discovered
    # servers; those of the first INFO of an attempt (first: true) are only
    # added.
    def process_info(line, discover: true, first: false)
      parsed_info = JSON.parse(line)
      skipped = []

      # INFO can be received asynchronously too,
      # so has to be done under the lock.
      synchronize do
        # Symbolize keys from parsed info line
        @server_info = parsed_info.each_with_object({}) do |(k, v), info|
          info[k.to_sym] = v
        end

        # Detect any announced server that we might not be aware of...
        connect_urls = @server_info[:connect_urls]
        if discover && !@options[:ignore_discovered_urls] && connect_urls
          uris = connect_urls.filter_map { |url| discovered_uri(url) }

          # A later list drops the discovered servers it no longer names.
          # The configured servers and the current one stay, and an empty
          # list changes nothing.
          if !first && !connect_urls.empty?
            server_pool.reject! do |srv|
              srv[:discovered] && [@uri, *uris].none? { |u| srv[:uri].hostname == u.hostname && srv[:uri].port == u.port }
            end
          end

          srvs = []
          uris.each do |u|
            # Skip in case it is the current server which we already know
            next if @uri.hostname == u.hostname && @uri.port == u.port

            present = server_pool.detect do |srv|
              srv[:uri].hostname == u.hostname && srv[:uri].port == u.port
            end

            # The first server that lists a server decides its credentials
            # and its TLS name.
            if !present
              # Let explicit user and pass options set the credentials.
              u.user = options[:user] if options[:user]
              u.password = options[:pass] if options[:pass]

              # Use creds from the current server if not set explicitly.
              if @uri
                u.user ||= @uri.user if @uri.user
                u.password ||= @uri.password if @uri.password
              end

              tls_name = @configured_servers.include?([u.hostname, u.port]) ? u.hostname : discovered_tls_name(u)

              # Over TLS, a server with no name to verify its certificate
              # against is not connected to. It is reported once per connect.
              if tls_name.nil? && client_using_secure_connection? && !@tls&.fetch(:hostname, nil)
                key = "#{u.host}:#{u.port}"
                skipped << without_tls_name_error(key) unless @without_tls_name[key]
                @without_tls_name[key] = true
                next
              end

              srv = {uri: u, reconnect_attempts: 0, discovered: true, hostname: u.hostname, tls_name: tls_name}
              srvs << srv
            end
          end
          srvs.shuffle! unless @options[:dont_randomize_servers]

          # Include in server pool but keep current one as the first one.
          server_pool.push(*srvs)
        end
      end
      skipped.each { |e| err_cb_call(self, e, nil) } if @err_cb

      @server_info
    end

    # The URI of a connect_urls entry, with the scheme of the current
    # connection, or nil to skip the entry. nats-server writes an entry as
    # host:port, with an IPv6 address in brackets. An entry with a scheme is
    # skipped, and so is one that is not host:port. User info in an entry is
    # dropped: a discovered server gets the client's own credentials.
    def discovered_uri(entry)
      return nil unless entry.is_a?(String) && !entry.include?("://")

      u = URI.parse("nats://#{entry}")
      return nil if u.host.to_s.empty? || !u.port&.between?(1, 65535) || !u.path.empty? || u.query || u.fragment

      URI.parse("#{@uri.scheme}://#{u.host}:#{u.port}")
    rescue URI::Error
      nil
    end

    # The name the certificate of a server discovered on the current
    # connection is verified against, and that is sent as SNI. A host name
    # is verified against itself. An IP address is one more address of the
    # current server: it is verified against the name the current server is
    # verified against, and so, over any number of hops, against the name
    # of a configured server, or a discovered host name. It has no name
    # when that name is an IP address too. With
    # tls: {verify_discovered_servers_by_ip: true}, an IP address is
    # verified against itself. tls: {hostname:} overrides every name.
    def discovered_tls_name(uri)
      return uri.hostname unless ip_address?(uri.hostname)
      return uri.hostname if verify_discovered_servers_by_ip?

      @hostname unless ip_address?(@hostname)
    end

    # The error for a discovered server, given as host:port, that has no
    # name to verify its certificate against.
    def without_tls_name_error(server)
      NATS::IO::ConnectError.new("nats: skipping the discovered server #{server}, which has no name to verify its certificate against; " \
        "tls: {hostname:} sets the name every server is verified against, or tls: {verify_discovered_servers_by_ip: true} " \
        "verifies a discovered IP address against itself, which is safe only where the CA that issued the certificates is not shared with others")
    end

    # Whether host is an IPv4 or IPv6 address.
    def ip_address?(host)
      IPAddr.new(host.to_s)
      true
    rescue IPAddr::Error
      false
    end

    def process_hdr(header)
      hdr = nil
      if header
        hdr = {}
        lines = header.lines

        # Check if the first line has an inline status and description.
        if lines.count > 0
          status_hdr = lines.first.rstrip
          status = status_hdr.slice(NATS_HDR_LINE_SIZE - 1, STATUS_MSG_LEN)

          if status && !status.empty?
            hdr[STATUS_HDR] = status

            if NATS_HDR_LINE_SIZE + 2 < status_hdr.bytesize
              desc = status_hdr.slice(NATS_HDR_LINE_SIZE + STATUS_MSG_LEN, status_hdr.bytesize)
              hdr[DESC_HDR] = desc unless desc.empty?
            end
          end
        end
        begin
          lines.slice(1, header.size).each do |line|
            line.rstrip!
            next if line.empty?
            key, value = line.strip.split(/\s*:\s*/, 2)
            hdr[key] = value
          end
        rescue => e
          e
        end
      end

      hdr
    end

    # Methods only used by the parser

    def process_pong
      # Take first pong wait and signal any flush in case there was one
      @pongs.synchronize do
        pong = @pongs.pop
        pong&.signal
      end
      @pings_outstanding -= 1
      @pongs_received += 1
    end

    # Received a ping so respond back with a pong
    def process_ping
      @pending_queue << PONG_RESPONSE
      @flush_queue << :ping
      pong = @pongs.new_cond
      @pongs.synchronize { @pongs << pong }
    end

    # Handles protocol errors being sent by the server.
    def process_err(err)
      # In case of permissions violation then dispatch the error callback
      # while holding the lock.
      e = synchronize do
        current = server_pool.first
        if err =~ /'Stale Connection'/
          @last_err = NATS::IO::StaleConnectionError.new(err)
        elsif current && current[:auth_required]
          # We cannot recover from auth errors so mark it to avoid
          # retrying to unecessarily next time.
          current[:error_received] = true
          @last_err = NATS::IO::AuthError.new(err)
        else
          @last_err = NATS::IO::ServerError.new(err)
        end
      end
      process_op_error(e)
    end

    def process_msg(subject, sid, reply, data, header)
      @stats[:in_msgs] += 1
      @stats[:in_bytes] += data.size

      # Throw away in case we no longer manage the subscription
      sub = nil
      synchronize { sub = @subs[sid] }
      return unless sub

      err = nil
      sub.synchronize do
        sub.received += 1

        # Check for auto_unsubscribe
        if sub.max
          case
          when sub.received > sub.max
            # Client side support in case server did not receive unsubscribe
            unsubscribe(sid)
            return
          when sub.received == sub.max
            # Cleanup here if we have hit the max..
            synchronize { @subs.delete(sid) }
          end
        end

        # In case of a request which requires a future
        # do so here already while holding the lock and return
        if sub.future
          future = sub.future
          hdr = process_hdr(header)
          sub.response = Msg.new(subject: subject, reply: reply, data: data, header: hdr, nc: self, sub: sub)
          future.signal

          return
        elsif sub.pending_queue
          # Async subscribers use a sized queue for processing
          # and should be able to consume messages in parallel.
          if (sub.pending_queue.size >= sub.pending_msgs_limit) \
            || (sub.pending_size >= sub.pending_bytes_limit)
            err = NATS::IO::SlowConsumer.new("nats: slow consumer, messages dropped")
          else
            hdr = process_hdr(header)

            # Only dispatch message when sure that it would not block
            # the main read loop from the parser.
            msg = Msg.new(subject: subject, reply: reply, data: data, header: hdr, nc: self, sub: sub)

            sub.dispatch(msg)
          end
        end
      end

      if err
        synchronize do
          @last_err = err
          err_cb_call(self, err, sub) if @err_cb
        end
      end
    end

    def select_next_server
      raise NATS::IO::NoServersError.new("nats: No servers available") if server_pool.empty?

      # Pick next from head of the list
      srv = server_pool.shift

      # Track connection attempts to this server
      srv[:reconnect_attempts] ||= 0
      srv[:reconnect_attempts] += 1

      # Back off in case we are reconnecting to it and have been connected
      sleep @options[:reconnect_time_wait] if should_delay_connect?(srv)

      # Set url of the server to which we would be connected
      @uri = srv[:uri]
      @uri.user = @options[:user] if @options[:user]
      @uri.password = @options[:pass] if @options[:pass]

      # Its TLS name, which a discovered IP address it lists inherits.
      @hostname = srv[:tls_name]

      srv
    end

    def server_using_secure_connection?
      @server_info[:ssl_required] || @server_info[:tls_required]
    end

    def client_using_secure_connection?
      @uri.scheme == "tls" || @tls
    end

    def tls_context
      return nil unless @tls

      # Allow prepared context and customizations via :tls opts
      return @tls[:context] if @tls[:context]

      @tls_context ||= OpenSSL::SSL::SSLContext.new.tap do |tls_context|
        # Use the default verification options from Ruby:
        # https://github.com/ruby/ruby/blob/96db72ce38b27799dd8e80ca00696e41234db6ba/ext/openssl/lib/openssl/ssl.rb#L19-L29
        #
        # Insecure TLS versions not supported already:
        # https://github.com/ruby/openssl/commit/3e5a009966bd7f806f7180d82cf830a04be28986
        #
        # With insecure_skip_verify there is no context of the user to leave
        # verification to, so this one verifies nothing.
        if insecure_skip_verify?
          tls_context.set_params(verify_mode: OpenSSL::SSL::VERIFY_NONE, verify_hostname: false)
        else
          # The client checks the name after the handshake (verify_server!),
          # where the error can list the names of the certificate.
          tls_context.set_params(verify_hostname: false)
        end
      end
    end

    # tls: {insecure_skip_verify: true} turns the client's check of the
    # server's certificate off. Only true does, so that a value such as
    # "false" keeps the check on.
    def insecure_skip_verify?
      !!@tls && @tls[:insecure_skip_verify] == true
    end

    # tls: {handshake_first: true} starts the TLS handshake before the server
    # sends INFO, for servers with handshake_first in their tls block.
    def handshake_first?
      !!@tls && !!@tls[:handshake_first]
    end

    # tls: {verify_discovered_servers_by_ip: true} verifies a discovered IP
    # address against itself, for clusters whose certificates carry only IP
    # addresses. Only true does.
    def verify_discovered_servers_by_ip?
      !!@tls && @tls[:verify_discovered_servers_by_ip] == true
    end

    # The server closes the connection when a payload is over max_payload from
    # INFO (a later async INFO can lower it). Reject before the bytes are
    # queued, so the socket stays up. The size is the PUB body, or the HPUB
    # header block and body together: that is the size the server measures.
    # A limit of 0, or none yet, is not a limit, and the server skips it too.
    # A closed client is reported as such before the size is considered.
    private def check_max_payload!(size)
      raise NATS::IO::ConnectionClosedError if closed?

      limit = @server_info[:max_payload]
      return unless limit.is_a?(Integer) && limit.positive? && size > limit

      raise NATS::IO::MaxPayloadError, "nats: maximum payload exceeded"
    end

    def send_command(command)
      raise NATS::IO::ConnectionClosedError if closed?

      establish_connection! if !status || (disconnected? && should_reconnect?)

      @pending_size += command.bytesize
      @pending_queue << command

      # TODO: kick flusher here in case pending_size growing large
    end

    # Auto unsubscribes the server by sending UNSUB command and throws away
    # subscription in case already present and has received enough messages.
    def unsubscribe(sub, opt_max = nil)
      sid = nil
      closed = nil
      sub.synchronize do
        sid = sub.sid
        closed = sub.closed
      end
      raise NATS::IO::BadSubscription.new("nats: invalid subscription") if closed

      opt_max_str = " #{opt_max}" unless opt_max.nil?
      send_command("UNSUB #{sid}#{opt_max_str}#{CR_LF}")
      @flush_queue << :unsub

      synchronize { sub = @subs[sid] }
      return unless sub
      synchronize do
        sub.max = opt_max
        @subs.delete(sid) unless sub.max && (sub.received < sub.max)
      end

      sub.synchronize do
        sub.closed = true
      end
    end

    def drain_sub(sub)
      sid = nil
      closed = nil
      sub.synchronize do
        sid = sub.sid
        closed = sub.closed
      end
      return if closed

      send_command("UNSUB #{sid}#{CR_LF}")
      @flush_queue << :drain

      sub.synchronize { sub.drained = true }
      synchronize { sub = @subs[sid] }
      nil unless sub
    end

    def do_drain
      # A reconnect that started after drain was called leaves no
      # connection to drain.
      reconnecting = synchronize do
        @status = DRAINING_SUBS unless reconnecting?
        reconnecting?
      end
      return close if reconnecting

      # Do unsubscribe protocol for all the susbcriptions, then have a single thread
      # waiting until all subs are done or drain timeout error reported to async error cb.
      subs = []
      @subs.each do |_, sub|
        next if sub == @resp_sub
        drain_sub(sub)
        subs << sub
      end
      force_flush!

      # Wait until all subs have no pending messages.
      drain_timeout = MonotonicTime.now + @options[:drain_timeout]
      to_delete = []

      loop do
        break if MonotonicTime.now > drain_timeout
        sleep 0.1

        # Wait until all subs are done.
        @subs.each do |_, sub|
          if (sub != @resp_sub) && (sub.pending_queue.size == 0)
            to_delete << sub
          end
        end
        next if to_delete.empty?

        to_delete.each do |sub|
          @subs.delete(sub.sid)
        end
        to_delete.clear

        # Wait until only the resp mux is remaining or there are no subscriptions.
        if @subs.count == 1
          _, sub = @subs.first
          if sub == @resp_sub
            break
          end
        elsif @subs.count == 0
          break
        end
      end

      subscription_executor.shutdown
      subscription_executor.wait_for_termination(@options[:drain_timeout])

      if MonotonicTime.now > drain_timeout
        e = NATS::IO::DrainTimeoutError.new("nats: draining connection timed out")
        err_cb_call(self, e, nil) if @err_cb
      end
      synchronize { @status = DRAINING_PUBS }

      # Remove resp mux handler in case there is one.
      unsubscribe(@resp_sub) if @resp_sub
      close
    end

    def send_flush_queue(s)
      @flush_queue << s
    end

    def delete_sid(sid)
      @subs.delete(sid)
    end

    def err_cb_call(nc, e, sub)
      return unless @err_cb

      cb = @err_cb
      case cb.arity
      when 0 then cb.call
      when 1 then cb.call(e)
      when 2 then cb.call(e, sub)
      else cb.call(nc, e, sub)
      end
    end

    def auth_connection?
      !@uri.user.nil?
    end

    def connect_command
      cs = {
        verbose: @options[:verbose],
        pedantic: @options[:pedantic],
        lang: NATS::IO::LANG,
        version: NATS::IO::VERSION,
        protocol: NATS::IO::PROTOCOL
      }
      cs[:name] = @options[:name] if @options[:name]

      if auth_connection?
        if @uri.password
          cs[:user] = @uri.user
          cs[:pass] = @uri.password
        else
          cs[:auth_token] = @uri.user
        end
      elsif @user_jwt_cb && @signature_cb
        nonce = @server_info[:nonce]
        cs[:jwt] = @user_jwt_cb.call
        cs[:sig] = @signature_cb.call(nonce)
      elsif @user_nkey_cb && @signature_cb
        nonce = @server_info[:nonce]
        cs[:nkey] = @user_nkey_cb.call
        cs[:sig] = @signature_cb.call(nonce)
      end

      cs[:auth_token] = @auth_token if @auth_token

      if @server_info[:headers]
        cs[:headers] = @server_info[:headers]
        cs[:no_responders] = if @options[:no_responders] == false
          @options[:no_responders]
        else
          @server_info[:headers]
        end
      end

      "CONNECT #{cs.to_json}#{CR_LF}"
    end

    # Handles errors from reading, parsing the protocol or stale connection.
    # the lock should not be held entering this function.
    def process_op_error(e)
      # A background thread being stopped by close or a reconnect sees
      # errors from that; it must not start another close or reconnect,
      # which would wait for the thread that is stopping it.
      return if stopping?

      should_bail = synchronize do
        connecting? || closed? || reconnecting?
      end
      return if should_bail

      synchronize do
        @last_err = e
        err_cb_call(self, e, nil) if @err_cb

        # If we were connected and configured to reconnect,
        # then trigger disconnect and start reconnection logic
        if connected? && should_reconnect?
          initiate_reconnect
          Thread.exit
          return
        end

        # Otherwise, stop trying to reconnect and close the connection
        @status = DISCONNECTED
      end

      # Otherwise close the connection to NATS
      close
    end

    def initiate_reconnect
      @status = RECONNECTING
      old_io = @io
      @io = nil

      # Wake a read loop blocked on the socket by shutting it down, and
      # close the socket only once the loop has stopped: on JRuby a close
      # right after the shutdown can leave the read blocked for good.
      if @read_loop_thread&.alive? && @read_loop_thread != Thread.current
        old_io&.shutdown_read
      end

      # TODO: Reconnecting pending buffer?

      generation = @close_generation

      # Do reconnect under a different thread than the one
      # in which we got the error.
      Thread.new do
        stop_threads!
        old_io&.close

        @subscription_executor.shutdown

        attempt_reconnect(generation)
      rescue NATS::IO::NoServersError => e
        @last_err = e
        close
      end
    end

    # Gathers data from the socket and sends it to the parser.
    def read_loop
      loop do
        return if stopping?

        should_bail = synchronize do
          # FIXME: In case of reconnect as well?
          @status == CLOSED or @status == RECONNECTING
        end
        if !@io || @io.closed? || should_bail
          return
        end

        # TODO: Remove timeout and just wait to be ready
        data = @io.read(NATS::IO::MAX_SOCKET_READ_BYTES)
        @parser.parse(data) if data
      rescue Errno::ETIMEDOUT
        # FIXME: We do not really need a timeout here...
        retry
      rescue => e
        # Asked to stop: the error comes from the socket being shut down.
        return if stopping?

        # In case of reading/parser errors, trigger
        # reconnection logic in case desired.
        process_op_error(e)
      end
    end

    # Waits for client to notify the flusher that it will be
    # it is sending a command.
    def flusher_loop
      loop do
        # Blocks waiting for the flusher to be kicked...
        @flush_queue.pop
        return if stopping?

        should_bail = synchronize do
          (@status != CONNECTED && !draining?) || @status == CONNECTING
        end
        return if should_bail

        # Skip in case nothing remains pending already.
        next if @pending_queue.empty?

        force_flush!

        synchronize do
          @pending_size = 0
        end
      end
    end

    def force_flush!
      # FIXME: should limit how many commands to take at once
      # since producers could be adding as many as possible
      # until reaching the max pending queue size.
      cmds = []
      cmds << @pending_queue.pop until @pending_queue.empty?
      if @io
        begin
          @io.write(cmds.join) unless cmds.empty?
        rescue => e
          synchronize do
            @last_err = e
            err_cb_call(self, e, nil) if @err_cb
          end

          process_op_error(e)
          nil
        end
      end
    end

    def ping_interval_loop(stop)
      loop do
        return if stop.wait(@options[:ping_interval])

        # Skip ping interval until connected
        next if !connected?

        if @pings_outstanding >= @options[:max_outstanding_pings]
          process_op_error(NATS::IO::StaleConnectionError.new("nats: stale connection"))
          return
        end

        @pings_outstanding += 1
        send_command(PING_REQUEST)
        @flush_queue << :ping
      end
    rescue => e
      process_op_error(e)
    end

    def process_connect_init
      # A server with handshake_first expects the TLS handshake before INFO.
      # A wss:// connection has its TLS before the WebSocket upgrade.
      tls_first = handshake_first? && %w[nats tls].include?(@uri.scheme)
      @io.setup_tls! if tls_first

      # A client that asks for TLS and has none yet starts it after INFO,
      # or fails the attempt. The servers of an INFO read before the TLS
      # handshake are not used, whether the attempt goes on or fails: the
      # discovered servers come from the INFOs received inside TLS.
      tls_after_info = client_using_secure_connection? && !tls_first && @uri.scheme != "wss"

      # FIXME: Can receive PING as well here in recent versions.
      line = @io.read_line(options[:connect_timeout])
      if !line || line.empty?
        raise NATS::IO::ConnectError.new("nats: protocol exception, INFO not received")
      end

      if (match = line.match(NATS::Protocol::INFO))
        info_json = match.captures.first
        process_info(info_json, discover: !tls_after_info, first: true)
      else
        raise NATS::IO::ConnectError.new("nats: protocol exception, INFO not valid")
      end

      if tls_first
        # The connection has TLS already.
      elsif server_using_secure_connection? && client_using_secure_connection?
        @io.setup_tls!
      # Server > v2.9.19 returns tls_required regardless of no_tls for WebSocket config being used so need to check URI.
      elsif server_using_secure_connection? && !client_using_secure_connection? && (@uri.scheme != "ws")
        raise NATS::IO::ConnectError.new("TLS/SSL required by server")
      # Server < v2.9.19 requiring TLS/SSL over websocket but not requiring it over standard protocol
      # doesn't send `tls_required` in its INFO so we need to check the URI scheme for WebSocket.
      elsif client_using_secure_connection? && !server_using_secure_connection? && (@uri.scheme != "wss")
        raise NATS::IO::ConnectError.new("TLS/SSL not supported by server")
      else
        # Otherwise, use a regular connection.
      end

      # Send connect and process synchronously. If using TLS,
      # it should have handled upgrading at this point.
      @io.write(connect_command)

      # Send ping/pong after connect
      @io.write(PING_REQUEST)

      next_op = next_connect_op(MonotonicTime.now + options[:connect_timeout])
      raise NATS::IO::ConnectError.new("expected PONG, got #{next_op}") unless next_op =~ NATS::Protocol::PONG

      # On a connection that started TLS after INFO, nats-server 2.12 and
      # later send an INFO right after the first PONG, inside TLS. The
      # client waits for it, to know the servers it lists when connect
      # returns. The version in the INFO read before the handshake decides
      # only whether the client waits.
      if tls_after_info && !@options[:ignore_discovered_urls] && sends_info_after_first_pong?(@server_info[:version])
        read_info_after_first_pong
      end
    end

    # Reads the next operation of an attempt after CONNECT, until deadline.
    # A PING is answered and +OK is skipped: in verbose mode the server
    # answers CONNECT with +OK. A -ERR fails the attempt with the server's
    # error.
    def next_connect_op(deadline)
      loop do
        timeout = deadline - MonotonicTime.now
        raise NATS::IO::SocketTimeoutError if timeout <= 0

        op = @io.read_line(timeout)
        case op
        when NATS::Protocol::PING
          @io.write(PONG_RESPONSE, timeout)
        when NATS::Protocol::OK
          # Skipped.
        when NATS::Protocol::ERR
          raise(@server_info[:auth_required] ? NATS::IO::AuthError.new($1) : NATS::IO::ServerError.new($1))
        else
          return op
        end
      end
    end

    # Reads the INFO that follows the first PONG, for up to connect_timeout
    # from that PONG. When none comes in time, the client reports connected
    # without it, and the read loop takes it when it comes. Any other
    # operation, or a closed connection, fails the attempt.
    def read_info_after_first_pong
      op = begin
        next_connect_op(MonotonicTime.now + options[:connect_timeout])
      rescue NATS::IO::SocketTimeoutError
        # A close from another thread can end the wait the same way.
        raise if closed?

        return
      end
      raise NATS::IO::ConnectError.new("expected INFO, got #{op}") unless op =~ NATS::Protocol::INFO

      process_info($1)
    end

    # Whether a server of this version sends an INFO right after the PONG
    # to the first PING, as nats-server does from 2.12.0 on. Only the three
    # numbers count, so a pre-release counts as its release.
    def sends_info_after_first_pong?(version)
      numbers = /\A(\d+)\.(\d+)\.(\d+)(?:[-+]|\z)/.match(version.to_s)&.captures&.map(&:to_i)
      !numbers.nil? && (numbers <=> [2, 12, 0]) >= 0
    end

    # Reconnect logic. generation is @close_generation from when the
    # reconnect started; a close since then cancels the reconnect.
    def attempt_reconnect(generation)
      return if closed_since?(generation)

      @disconnect_cb&.call(@last_err)

      # Clear sticky error
      @last_err = nil

      # Do reconnect
      srv = nil
      begin
        return if closed_since?(generation)

        srv = select_next_server

        # Establish TCP connection with new server
        @io = create_socket(srv)
        @io.connect
        @stats[:reconnects] += 1

        # Established TCP connection successfully so can start connect
        process_connect_init

        # Reset reconnection attempts if connection is valid
        srv[:reconnect_attempts] = 0
        srv[:auth_required] ||= true if @server_info[:auth_required]

        # Add back to rotation since successfully connected
        server_pool << srv
      rescue NATS::IO::NoServersError => e
        raise e
      rescue => e
        # In case there was an error from the server check
        # to see whether need to take it out from rotation
        srv[:auth_required] ||= true if @server_info[:auth_required]
        server_pool << srv if can_reuse_server?(srv)

        @last_err = e

        # Trigger async error handler
        err_cb_call(self, e, nil) if @err_cb

        # Continue retrying until there are no options left in the server pool
        retry
      end

      # Under the lock, so that a concurrent close either cancels this or
      # finds the new connection in place and closes it.
      synchronize do
        if @close_generation != generation
          @io.close
          @io = nil
          return
        end

        # Clear pending flush calls and reset state before restarting loops
        @flush_queue.clear
        @pings_outstanding = 0
        @pongs_received = 0

        # Replay all subscriptions
        @subs.each_pair do |sid, sub|
          @io.write("SUB #{sub.subject} #{sub.queue} #{sid}#{CR_LF}")
        end

        # Flush anything which was left pending, in case of errors during flush
        # then we should raise error then retry the reconnect logic
        cmds = []
        cmds << @pending_queue.pop until @pending_queue.empty?
        @io.write(cmds.join) unless cmds.empty?
        @status = CONNECTED
        @pending_size = 0

        # Reset parser state here to avoid unknown protocol errors
        # on reconnect...
        @parser.reset!

        # Now connected to NATS, and we can restart parser loop, flusher
        # and ping interval
        start_threads!
      end

      @reconnect_cb&.call
    end

    def closed_since?(generation)
      synchronize { @close_generation != generation }
    end

    def close_connection(conn_status, do_cbs = true)
      synchronize do
        @connect_called = false
        if @status == CLOSED
          @status = conn_status
          return
        end
        @close_generation += 1
      end

      stop_threads!

      @subscription_executor&.shutdown
      @subscription_executor&.wait_for_termination(options[:close_timeout])

      # TODO: Delete any other state which we are not using here too.
      synchronize do
        @pongs.synchronize do
          @pongs.each do |pong|
            pong.signal
          end
          @pongs.clear
        end

        # Try to write any pending flushes in case
        # we have a connection then close it. While connecting or
        # reconnecting there is none: @io is an attempt that has not sent
        # CONNECT, or has failed.
        should_flush = !reconnecting? && !connecting? && @pending_queue && @io && @io.socket && !@io.closed?
        if should_flush
          begin
            cmds = []
            cmds << @pending_queue.pop until @pending_queue.empty?

            # FIXME: Fails when empty on TLS connection?
            @io.write(cmds.join) unless cmds.empty?
          rescue => e
            @last_err = e
            err_cb_call(self, e, nil) if @err_cb
          end
        end

        # Destroy any remaining subscriptions.
        @subs.clear

        # A close from one of these callbacks closes without calling them
        # again.
        if do_cbs && @close_callbacks_thread != Thread.current
          begin
            @close_callbacks_thread = Thread.current
            @disconnect_cb&.call(@last_err)
            @close_cb&.call
          ensure
            @close_callbacks_thread = nil
          end
        end

        @status = conn_status

        # Close the established connection in case
        # we still have it.
        if @io
          @io.close if @io.socket
          @io = nil
        end
      end
    end

    # Asks the read loop, flusher and ping threads to stop, wakes them from
    # wherever they block, and waits for them to finish.
    #
    # They are never killed: Thread#exit on a thread that is waiting for
    # the client lock can swallow the lock's wakeup, so that the next
    # thread waiting for the lock sleeps forever on an unlocked lock (#183).
    def stop_threads!(timeout = NATS::IO::THREADS_STOP_TIMEOUT)
      threads = [@read_loop_thread, @flusher_thread, @ping_interval_thread].compact
      threads.each { |t| t[:nats_stop]&.stop! } # also wakes the ping thread

      begin
        @flush_queue&.push(:fallout, true)
      rescue ThreadError
        # Queue is full, so the flusher is awake already.
      end
      # Wake the read loop if it is blocked on the socket. Only while it
      # runs: shutdown acts on the socket itself, which a forked child
      # (whose threads are gone) shares with the parent.
      if @read_loop_thread&.alive? && @read_loop_thread != Thread.current
        @io&.shutdown_read
      end

      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
      threads.each do |t|
        next if t == Thread.current

        t.join([deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max)
      end
    end

    def stopping?
      Thread.current[:nats_stop]&.stopped?
    end

    def start_thread(name, stop, &block)
      thread = Thread.new(&block)
      thread[:nats_stop] = stop
      thread.name = name
      thread.abort_on_exception = true
      thread
    end

    def start_threads!
      # Reading loop for gathering data
      @read_loop_thread = start_thread("nats:read_loop", NATS::IO::StopSignal.new) { read_loop }

      # Flusher loop for sending commands
      @flusher_thread = start_thread("nats:flusher_loop", NATS::IO::StopSignal.new) { flusher_loop }

      # Ping interval handling for keeping alive the connection
      ping_stop = NATS::IO::StopSignal.new
      @ping_interval_thread = start_thread("nats:ping_loop", ping_stop) { ping_interval_loop(ping_stop) }

      # Subscription handling thread pool
      @subscription_executor = Concurrent::ThreadPoolExecutor.new(
        name: "nats:subscription", # threads will be given names like nats:subscription-worker-1
        max_threads: NATS::IO::DEFAULT_TOTAL_SUB_CONCURRENCY,
        # JRuby has a bug on certain Java version of not creating new threads:
        # https://github.com/ruby-concurrency/concurrent-ruby/issues/864
        min_threads: defined?(JRUBY_VERSION) ? 2 : 0
      )
    end

    # Prepares requests subscription that handles the responses
    # for the new style request response.
    def start_resp_mux_sub!
      @resp_sub_prefix = new_inbox
      @resp_map = Hash.new { |h, k| h[k] = {} }

      @resp_sub = Subscription.new
      @resp_sub.subject = "#{@resp_sub_prefix}.*"
      @resp_sub.received = 0
      @resp_sub.nc = self

      # FIXME: Allow setting pending limits for responses mux subscription.
      @resp_sub.pending_msgs_limit = NATS::IO::DEFAULT_SUB_PENDING_MSGS_LIMIT
      @resp_sub.pending_bytes_limit = NATS::IO::DEFAULT_SUB_PENDING_BYTES_LIMIT
      @resp_sub.pending_queue = SizedQueue.new(@resp_sub.pending_msgs_limit)
      @resp_sub.callback = proc do |msg|
        # Pick the token and signal the request under the mutex
        # from the subscription itself.
        token = msg.subject.split(".").last
        future = nil
        synchronize do
          future = @resp_map[token][:future]
          @resp_map[token][:response] = msg
        end

        # Signal back that the response has arrived
        # in case the future has not been yet delete.
        @resp_sub.synchronize do
          future.signal if future
        end
      end

      sid = (@ssid += 1)
      @resp_sub.sid = sid
      @subs[sid] = @resp_sub
      send_command("SUB #{@resp_sub.subject} #{sid}#{CR_LF}")
      @flush_queue << :sub
    end

    def can_reuse_server?(server)
      return false if server.nil?

      # We can always reuse servers with infinite reconnects settings
      return true if @options[:max_reconnect_attempts] < 0

      # In case of hard errors like authorization errors, drop the server
      # already since won't be able to connect.
      return false if server[:error_received]

      # We will retry a number of times to reconnect to a server.
      server[:reconnect_attempts] <= @options[:max_reconnect_attempts]
    end

    def should_delay_connect?(server)
      server[:was_connected] && server[:reconnect_attempts] >= 0
    end

    def should_not_reconnect?
      !@options[:reconnect]
    end

    def should_reconnect?
      @options[:reconnect]
    end

    def create_socket(srv)
      socket_class = case @uri.scheme
      when "nats", "tls"
        NATS::IO::Socket
      when "ws", "wss"
        require_relative "websocket"
        NATS::IO::WebSocket
      else
        raise NotImplementedError, "#{@uri.scheme} protocol is not supported, check NATS cluster URL spelling"
      end

      # tls: {hostname:} sets the name every server is verified against,
      # and that is sent as SNI. discovered: a discovered server, verified
      # against the name the client gave it.
      hostname = @tls&.fetch(:hostname, nil)

      socket_class.new(
        uri: @uri,
        tls: {context: tls_context, hostname: hostname || @hostname, insecure_skip_verify: insecure_skip_verify?,
              discovered: !!srv[:discovered] && !hostname},
        connect_timeout: NATS::IO::DEFAULT_CONNECT_TIMEOUT
      )
    end

    def setup_nkeys_connect
      begin
        require "nkeys"
        require "base64"
      rescue LoadError
        raise(Error, "nkeys is not installed")
      end

      if @nkeys_seed
        @user_nkey_cb = nkey_cb_for_nkey_file(@nkeys_seed)
        @signature_cb = signature_cb_for_nkey_file(@nkeys_seed)
      elsif @user_credentials
        # When the credentials are within a single decorated file.
        @user_jwt_cb = jwt_cb_for_creds_file(@user_credentials)
        @signature_cb = signature_cb_for_creds_file(@user_credentials)
      end
    end

    def signature_cb_for_nkey_file(nkey)
      proc { |nonce|
        seed = File.read(nkey).chomp
        kp = NKEYS.from_seed(seed)
        raw_signed = kp.sign(nonce)
        kp.wipe!
        encoded = Base64.urlsafe_encode64(raw_signed)
        encoded.gsub("=", "")
      }
    end

    def nkey_cb_for_nkey_file(nkey)
      proc {
        seed = File.read(nkey).chomp
        kp = NKEYS.from_seed(seed)

        # Take a copy since original will be gone with the wipe.
        pub_key = kp.public_key.dup
        kp.wipe!

        pub_key
      }
    end

    def jwt_cb_for_creds_file(creds)
      proc {
        jwt_start = "BEGIN NATS USER JWT"
        found = false
        jwt = nil

        File.readlines(creds).each do |line|
          if found
            jwt = line.chomp
            break
          elsif line.include?(jwt_start)
            found = true
          end
        end

        raise(Error, "No JWT found in #{creds}") if !found

        jwt
      }
    end

    def signature_cb_for_creds_file(creds)
      proc { |nonce|
        seed_start = "BEGIN USER NKEY SEED"
        found = false
        seed = nil

        File.readlines(creds).each do |line|
          if found
            seed = line.chomp
            break
          elsif line.include?(seed_start)
            found = true
          end
        end

        raise(Error, "No nkey user seed found in #{creds}") if !found

        kp = NKEYS.from_seed(seed)
        raw_signed = kp.sign(nonce)

        # seed is a reference so also cleared when doing wipe,
        # which can be done since Ruby strings are mutable.
        kp.wipe
        encoded = Base64.urlsafe_encode64(raw_signed)

        # Remove padding
        encoded.gsub("=", "")
      }
    end

    def process_uri(uris)
      uris.gsub(/\s+/, "").split(",").map do |uri|
        # Scheme
        uri = "nats://#{uri}" if !uri.include?("://")

        uri_object = URI(uri)

        # Host and Port
        uri_object.hostname ||= "localhost"
        uri_object.port ||= DEFAULT_PORT.fetch(uri_object.scheme.to_sym, DEFAULT_PORT[:nats])

        uri_object
      end
    end
  end

  module IO
    include Status

    # Client creates a connection to the NATS Server.
    Client = ::NATS::Client

    MAX_RECONNECT_ATTEMPTS = 10
    RECONNECT_TIME_WAIT = 2

    # Maximum accumulated pending commands bytesize before forcing a flush.
    MAX_PENDING_SIZE = 32768

    # Maximum number of flush kicks that can be queued up before we block.
    MAX_FLUSH_KICK_SIZE = 1024

    # Maximum number of bytes which we will be gathering on a single read.
    # TODO: Make dynamic?
    MAX_SOCKET_READ_BYTES = 32768

    # Ping intervals
    DEFAULT_PING_INTERVAL = 120
    DEFAULT_PING_MAX = 2

    # Default IO timeouts
    DEFAULT_CONNECT_TIMEOUT = 2
    DEFAULT_READ_WRITE_TIMEOUT = 2
    DEFAULT_DRAIN_TIMEOUT = 30
    DEFAULT_CLOSE_TIMEOUT = 30

    # How long to wait for the read loop, flusher and ping threads to
    # stop on close or reconnect.
    THREADS_STOP_TIMEOUT = 5

    # Asks a background thread to stop, and lets it sleep until then.
    class StopSignal
      def initialize
        @mutex = Mutex.new
        @cond = ConditionVariable.new
        @stopped = false
      end

      def stop!
        @mutex.synchronize do
          @stopped = true
          @cond.broadcast
        end
      end

      def stopped?
        @stopped
      end

      # Sleeps up to timeout seconds; returns whether stop! was called.
      def wait(timeout)
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
        @mutex.synchronize do
          until @stopped
            left = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
            break if left <= 0

            @cond.wait(@mutex, left)
          end
          @stopped
        end
      end
    end

    # Default Pending Limits
    DEFAULT_SUB_PENDING_MSGS_LIMIT = 65536
    DEFAULT_SUB_PENDING_BYTES_LIMIT = 65536 * 1024

    DEFAULT_TOTAL_SUB_CONCURRENCY = 24
    DEFAULT_SINGLE_SUB_CONCURRENCY = 1

    # Implementation adapted from https://github.com/redis/redis-rb
    class Socket
      attr_accessor :socket

      def initialize(options = {})
        @uri = options[:uri]
        @connect_timeout = options[:connect_timeout]
        @write_timeout = options[:write_timeout]
        @read_timeout = options[:read_timeout]
        @socket = nil
        @tls = options[:tls]
      end

      def connect
        addrinfo = ::Socket.getaddrinfo(@uri.hostname, nil, ::Socket::AF_UNSPEC, ::Socket::SOCK_STREAM)
        addrinfo.each_with_index do |ai, i|
          @socket = connect_addrinfo(ai, @uri.port, @connect_timeout)
          break
        rescue SystemCallError => e
          # Give up if no more available
          raise e if addrinfo.length == i + 1
        end

        # Set TCP no delay by default
        @socket.setsockopt(::Socket::IPPROTO_TCP, ::Socket::TCP_NODELAY, 1)
      end

      # (Re-)connect using secure connection if server and client agreed on using it.
      def setup_tls!
        # Bytes the server sent after INFO and before the handshake are
        # dropped: from here on, only what comes through TLS is read.
        @unread&.clear

        # Setup TLS connection by rewrapping the socket
        tls_socket = OpenSSL::SSL::SSLSocket.new(@socket, @tls.fetch(:context))

        # Close TCP socket after closing TLS socket as well.
        tls_socket.sync_close = true

        # Sets SNI, and the name that a context with verify_hostname checks
        # during the handshake on CRuby:
        # https://github.com/ruby/openssl/commit/028e495734e9e6aa5dba1a2e130b08f66cf31a21
        tls_socket.hostname = @tls[:hostname]

        begin
          tls_socket.connect
        rescue OpenSSL::SSL::SSLError => e
          e = OpenSSL::SSL::SSLError.new(name_check_failed(tls_socket.peer_cert_chain&.first)) if name_check_failed?(tls_socket)
          # Nothing is sent on a connection whose handshake failed.
          tls_socket.close
          raise e
        end
        verify_server!(tls_socket) unless @tls[:insecure_skip_verify]
        @socket = tls_socket
      end

      # Reads a line, up to and including "\n", or returns nil when the
      # connection is closed first. A read from the socket can take more
      # than the line, as one TLS record can carry several lines, so the
      # rest is kept for the next read_line or read. The deadline counts
      # from the call, for the whole line.
      def read_line(deadline = nil)
        @unread ||= String.new
        limit = deadline && MonotonicTime.now + deadline
        until (idx = @unread.index("\n"))
          raise NATS::IO::SocketTimeoutError if limit && MonotonicTime.now >= limit

          @unread << read_socket(MAX_SOCKET_READ_BYTES, limit)
        end
        @unread.slice!(0, idx + 1)
      rescue EOFError
        nil
      end

      def read(max_bytes, deadline = nil)
        # Hand over what read_line read beyond its last line first.
        return @unread.slice!(0, max_bytes) if @unread && !@unread.empty?

        read_socket(max_bytes, deadline && MonotonicTime.now + deadline)
      rescue EOFError => e
        if (RUBY_ENGINE == "jruby") && (e.message == "No message available")
          # FIXME: <EOFError: No message available> can happen in jruby
          # even though seems it is temporary and eventually possible
          # to read from socket.
          return nil
        end
        raise Errno::ECONNRESET
      end

      def write(data, deadline = nil)
        length = data.bytesize
        total_written = 0

        loop do
          written = @socket.write_nonblock(data)

          total_written += written
          break total_written if total_written >= length
          data = data.byteslice(written..-1)
        rescue ::IO::WaitWritable
          if ::IO.select(nil, [@socket], nil, deadline)
            retry
          else
            raise NATS::IO::SocketTimeoutError
          end
        rescue ::IO::WaitReadable
          if ::IO.select([@socket], nil, nil, deadline)
            retry
          else
            raise NATS::IO::SocketTimeoutError
          end
        end
      rescue EOFError
        raise Errno::ECONNRESET
      end

      def close
        @socket.close
      end

      # Makes a read blocked on the socket in another thread return,
      # while writes keep working.
      def shutdown_read
        io = @socket.respond_to?(:to_io) ? @socket.to_io : @socket
        io.shutdown(::Socket::SHUT_RD)
      rescue IOError, SystemCallError
        # Already closed or not connected.
      end

      def closed?
        @socket.closed?
      end

      private

      # limit: a MonotonicTime.now value, or nil to wait without one. A TLS
      # socket can be readable and still raise IO::WaitReadable until the
      # rest of a record comes, so each wait takes only the time left.
      def read_socket(max_bytes, limit)
        @socket.read_nonblock(max_bytes)
      rescue ::IO::WaitReadable
        if ::IO.select([@socket], nil, nil, time_left(limit))
          retry
        else
          raise NATS::IO::SocketTimeoutError
        end
      rescue ::IO::WaitWritable
        if ::IO.select(nil, [@socket], nil, time_left(limit))
          retry
        else
          raise NATS::IO::SocketTimeoutError
        end
      end

      # The seconds until limit, or nil without one. Raises
      # NATS::IO::SocketTimeoutError once limit has passed.
      def time_left(limit)
        return nil unless limit

        left = limit - MonotonicTime.now
        raise NATS::IO::SocketTimeoutError if left <= 0

        left
      end

      # A context checks only what it is set up to check: one made with
      # OpenSSL::SSL::SSLContext.new checks nothing, and jruby-openssl before
      # 0.19.0 checks no name during the handshake. So the client checks the
      # chain and the name after every handshake, before it sends anything.
      def verify_server!(tls_socket)
        # jruby-openssl keeps the result of the last check per context, so
        # after a resumed session, or with another handshake on the same
        # context, the result can be that of another server. With VERIFY_PEER
        # it fails the handshake when the chain does not verify.
        if RUBY_ENGINE == "jruby"
          if (tls_socket.context.verify_mode.to_i & OpenSSL::SSL::VERIFY_PEER).zero?
            raise OpenSSL::SSL::SSLError, "certificate verify failed (the context does not set VERIFY_PEER) for #{@uri.host}:#{@uri.port}"
          end
        elsif (result = tls_socket.verify_result) != OpenSSL::X509::V_OK
          # A context with verify_hostname but without VERIFY_PEER completes
          # the handshake after the name check failed.
          raise OpenSSL::SSL::SSLError, name_check_failed(tls_socket.peer_cert) if name_check_failed?(tls_socket)
          raise OpenSSL::SSL::SSLError, "certificate verify failed (#{verify_error_string(result)}) for #{@uri.host}:#{@uri.port}"
        end

        cert = tls_socket.peer_cert
        unless certificate_identity?(cert, @tls[:hostname])
          raise OpenSSL::SSL::SSLError, name_check_failed(cert)
        end
      rescue
        tls_socket.close
        raise
      end

      # Whether the certificate is issued for name, by the rules of CRuby's
      # OpenSSL::SSL.verify_certificate_identity: the DNS names and IP
      # addresses of subjectAltName, else the common name. That of
      # jruby-openssl before 0.19.0 compares the printed names, in which ::1
      # is 0:0:0:0:0:0:0:1.
      def certificate_identity?(cert, name)
        return false unless cert

        ip = begin
          IPAddr.new(name).hton
        rescue IPAddr::Error
          nil
        end
        sans = subject_alt_names(cert).select { |san| san.tag == 2 || san.tag == 7 }
        if sans.empty?
          return cert.subject.to_a.any? { |oid, value| oid == "CN" && OpenSSL::SSL.verify_hostname(name, value) }
        end

        sans.any? { |san| (san.tag == 2) ? OpenSSL::SSL.verify_hostname(name, san.value) : san.value == ip }
      rescue OpenSSL::ASN1::ASN1Error
        false
      end

      # The GeneralName entries of the certificate's subjectAltName: tag 2 is
      # a DNS name, tag 7 an IP address in network byte order.
      def subject_alt_names(cert)
        cert.extensions.select { |ext| ext.oid == "subjectAltName" }.flat_map do |ext|
          ostr = OpenSSL::ASN1.decode(ext.to_der).value.last
          OpenSSL::ASN1.decode(ostr.value).value
        end
      end

      # Whether the handshake failed on the name: on CRuby a context with
      # verify_hostname checks it during the handshake.
      def name_check_failed?(tls_socket)
        defined?(OpenSSL::X509::V_ERR_HOSTNAME_MISMATCH) &&
          tls_socket.verify_result == OpenSSL::X509::V_ERR_HOSTNAME_MISMATCH
      end

      # The error for a certificate that is not issued for the name the
      # server is verified against: that name, the names the certificate is
      # issued for (at most four) and the setting for the name. Without the
      # certificate it leaves the names out: OpenSSL 1.1 keeps none when the
      # name check fails during the handshake. For a discovered server, also
      # what the cluster can advertise instead, and the setting for
      # certificates that carry the server's IP address.
      def name_check_failed(cert)
        names = cert ? certificate_names(cert) : []
        text = "hostname #{@tls[:hostname].inspect} does not match the server certificate of #{@uri.host}:#{@uri.port}"
        if cert
          issued_for = names.empty? ? "no name" : names.first(4).map(&:inspect).join(", ")
          issued_for += " and #{names.size - 4} more" if names.size > 4
          text += ", which is issued for #{issued_for}"
        end
        text += "; tls: {hostname:} sets the name every server is verified against"
        return text unless @tls[:discovered]

        advertise = %w[ws wss].include?(@uri.scheme) ? "advertise in the websocket block of nats-server" : "client_advertise in nats-server"
        text += ", or each server of the cluster can advertise a name its certificate is issued for (#{advertise})"
        if issued_for_address?(names)
          text += ", or tls: {verify_discovered_servers_by_ip: true} verifies a discovered IP address against itself, " \
            "which is safe only where the CA that issued the certificates is not shared with others"
        end
        text
      end

      # Whether names hold the IP address the server was dialed at.
      def issued_for_address?(names)
        names.include?(IPAddr.new(@uri.hostname).to_s)
      rescue IPAddr::Error
        false
      end

      # The names certificate_identity? checks: the DNS names and IP
      # addresses of subjectAltName, else the common name.
      def certificate_names(cert)
        names = subject_alt_names(cert).filter_map do |san|
          case san.tag
          when 2 then san.value
          when 7 then IPAddr.new_ntoh(san.value).to_s if [4, 16].include?(san.value.bytesize)
          end
        end
        return names unless names.empty?

        cert.subject.to_a.filter_map { |oid, value| value if oid == "CN" }
      rescue OpenSSL::ASN1::ASN1Error
        []
      end

      def verify_error_string(code)
        store_ctx = OpenSSL::X509::StoreContext.new(OpenSSL::X509::Store.new)
        store_ctx.error = code
        store_ctx.error_string
      end

      def connect_addrinfo(ai, port, timeout)
        sock = ::Socket.new(::Socket.const_get(ai[0]), ::Socket::SOCK_STREAM, 0)
        sockaddr = ::Socket.pack_sockaddr_in(port, ai[3])

        begin
          sock.connect_nonblock(sockaddr)
        rescue Errno::EINPROGRESS, Errno::EALREADY, ::IO::WaitWritable
          unless ::IO.select(nil, [sock], nil, @connect_timeout)
            raise NATS::IO::SocketTimeoutError
          end

          # Check SO_ERROR before the connect_nonblock retry below; some
          # kernels (e.g. Darwin 27) answer the retry connect(2) with
          # EISCONN even when the connection has failed:
          # https://bugs.ruby-lang.org/issues/22223
          error = sock.getsockopt(::Socket::SOL_SOCKET, ::Socket::SO_ERROR).int
          raise SystemCallError.new("connect(2) for #{ai[3]}:#{port}", error) unless error.zero?

          # Confirm that connection was established
          begin
            sock.connect_nonblock(sockaddr)
          rescue Errno::EISCONN
            # Connection was established without issues.
          end
        end

        sock
      rescue => e
        sock&.close
        # JRuby raises a plain IOError for a refused connection.
        if (RUBY_ENGINE == "jruby") && e.is_a?(IOError) && e.message.include?("Connection refused")
          raise Errno::ECONNREFUSED
        end
        raise
      end
    end
  end

  NANOSECONDS = 1_000_000_000

  class MonotonicTime
    # Implementation of MonotonicTime adapted from
    # https://github.com/ruby-concurrency/concurrent-ruby/
    class << self
      if defined?(Process::CLOCK_MONOTONIC)
        def now
          Process.clock_gettime(Process::CLOCK_MONOTONIC)
        end
      elsif RUBY_ENGINE == "jruby"
        def now
          java.lang.System.nanoTime / 1_000_000_000.0
        end
      else
        def now
          # Fallback to regular time behavior
          ::Time.now.to_f
        end
      end

      def with_nats_timeout(timeout)
        start_time = now
        yield
        end_time = now
        duration = end_time - start_time
        if duration > timeout
          raise NATS::Timeout.new("nats: timeout")
        end
      end

      def since(t0)
        now - t0
      end
    end
  end
end
