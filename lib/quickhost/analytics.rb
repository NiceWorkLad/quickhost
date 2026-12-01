require "json"
require "shellwords"
require "tempfile"
require "time"

module Quickhost
  # The visitor dashboard: a GoatCounter container on the server, routed by kamal-proxy and
  # locked behind GoatCounter's own login. Every site started while it runs gets GoatCounter's
  # counter script (see BuildContext::AUTH_SCRIPT), and they all report to one dashboard with
  # paths like "ball-game.whittleadams.com/about".
  #
  # GoatCounter drops bots itself (by user agent, and count.js flags headless browsers), and
  # most bots never run JavaScript at all, so what the dashboard shows is people.
  #
  # Where it lives is stored as a label on its container, like everything else, so deploys from
  # any machine (and the updater) find it. The login lives in GoatCounter's own database, in a
  # Docker volume that outlives the container.
  class AnalyticsService
    CONTAINER = "qh-analytics".freeze
    SERVICE = "qh-analytics".freeze       # kamal-proxy service name
    IMAGE = "arp242/goatcounter:2.7.0".freeze
    VOLUME = "qh-analytics-data".freeze
    DATA_DIR = "/home/goatcounter/goatcounter-data".freeze
    PORT = 8080
    HOST_LABEL = "quickhost.analytics.host".freeze
    EMAIL = /\A[^@\s]+@[^@\s]+\z/

    Status = Struct.new(:state, :host, keyword_init: true) do
      def installed? = !state.nil?
      def running? = state == "running"
    end

    # [email, password] when the last start or password change set a password; else nil.
    attr_reader :credentials

    def initialize(config:, remote:, out: $stdout)
      @config = config
      @remote = remote
      @out = out
    end

    def scheme = @config.tls ? "https" : "http"

    def status
      res = docker("inspect", "-f", %({{.State.Status}}|{{index .Config.Labels "#{HOST_LABEL}"}}),
                   CONTAINER, allow_fail: true)
      return Status.new unless res.ok? && !res.out.strip.empty?

      state, host = res.out.strip.split("|", 2)
      Status.new(state: state, host: host.to_s.empty? ? nil : host)
    end

    # The email to log in with (the dashboard's first user).
    def login_email
      res = goatcounter("db", "query", "select email from users order by user_id limit 1")
      res.ok? ? res.out.lines.map(&:strip).reject(&:empty?)[1] : nil
    end

    # Where sites send their counts, or nil when the dashboard isn't running.
    def url
      st = status
      st.running? && st.host ? "#{scheme}://#{st.host}" : nil
    end

    # Starts (or restarts / upgrades / moves) the dashboard. Its data lives in a Docker volume,
    # so this never loses counts. The login (email, password) is created the first time only;
    # password: nil generates one.
    def start(host:, email: nil, password: nil)
      @credentials = nil
      email ||= "quickhost@#{@config.base_domain}"
      raise Error, "#{email.inspect} doesn't look like an email address (it's only used to log in)" unless email.match?(EMAIL)
      check_password!(password) if password
      previous = status

      @out.puts "→ Fetching #{IMAGE} on #{@config.server}"
      docker("pull", "-q", IMAGE)
      @out.puts "→ Starting #{CONTAINER}"
      docker("rm", "-f", CONTAINER, allow_fail: true)
      docker("run", "-d", "--name", CONTAINER, "--network", @config.network, "--restart", "unless-stopped",
             "--label", "#{HOST_LABEL}=#{host}",
             "-v", "#{VOLUME}:#{DATA_DIR}",
             IMAGE, "serve", "-automigrate", "-listen", ":#{PORT}", "-tls", "http")

      @out.puts "→ Routing #{scheme}://#{host} → #{CONTAINER}"
      args = ["deploy", SERVICE, "--target", "#{CONTAINER}:#{PORT}", "--host", host, "--health-check-path", "/status"]
      args << "--tls" if @config.tls
      result = proxy(*args, allow_fail: true)
      unless result.ok?
        docker("rm", "-f", CONTAINER, allow_fail: true)
        raise Error, "kamal-proxy refused the dashboard route.\n#{result.err.strip}"
      end

      ensure_site(host, email, password, previous_host: previous.host)
    end

    def stop
      proxy("remove", SERVICE, allow_fail: true)
      docker("rm", "-f", CONTAINER, allow_fail: true)
    end

    # Sets a new login password (the given one, or a generated one).
    def reset_password(password = nil)
      st = status
      raise Error, "The dashboard isn't running. Start it with: quickhost analytics start" unless st.running?

      email = login_email or raise Error, "Couldn't find the dashboard's login in its database"
      password = check_password!(password || Auth.generate_password)
      goatcounter_with_password(password, "db", "update", "user", "-find", email, "-password")
      @credentials = [email, password]
    end

    private

    def ensure_site(host, email, password, previous_host:)
      return if goatcounter("db", "show", "site", "-find", host).ok?

      if previous_host && previous_host != host && goatcounter("db", "show", "site", "-find", previous_host).ok?
        @out.puts "→ Moving the dashboard from #{previous_host} to #{host}"
        goatcounter("db", "update", "site", "-find", previous_host, "-vhost", host, allow_fail: false)
        restart
        return
      end

      @out.puts "→ Creating the dashboard login (#{email})"
      password ||= Auth.generate_password
      goatcounter_with_password(password, "db", "create", "site", "-createdb", "-vhost", host,
                                "-user.email", email, "-user.password")
      @credentials = [email, password]
    end

    # GoatCounter only takes passwords as an argument, so the password goes over ssh on stdin
    # and is put on the command line inside the container. That keeps it out of the ssh
    # command, shell history and quickhost's own log.
    def goatcounter_with_password(password, *args)
      file = Tempfile.new("qh-pw")
      file.write(password)
      file.close
      script = "exec goatcounter #{Shellwords.join(args)} \"$(cat)\""
      docker("exec", "-i", CONTAINER, "sh", "-c", script, input: file.path)
    ensure
      file&.unlink
    end

    # GoatCounter caches sites, so a changed vhost needs a restart to take effect.
    def restart = docker("restart", CONTAINER)

    def goatcounter(*args, allow_fail: true) = docker("exec", CONTAINER, "goatcounter", *args, allow_fail: allow_fail)

    def check_password!(password)
      raise Error, "The dashboard password must be 8 to 50 characters" unless password.to_s.bytesize.between?(8, 50)

      password
    end

    def docker(*args, **opts) = @remote.run("docker", *args, **opts)
    def proxy(*args, **opts) = @remote.run("docker", "exec", @config.proxy_container, "kamal-proxy", *args, **opts)
  end

  # Every request that reached the server, from kamal-proxy's request log, split into people
  # and bots. The dashboard only ever sees people; this is where the rest shows up.
  #
  # "People" here means a browser-like user agent, which some bots fake, so treat these numbers
  # as rough. The dashboard's counts (which need JavaScript to run) are the accurate ones.
  class Traffic
    BOT_UA = %r{
      bot\b|bot/|crawl|spider|slurp|scrap|fetch|archiver|curl|wget|python|httpx|aiohttp|go-http|okhttp|java/|
      libwww|perl|ruby|php|axios|node-fetch|undici|headless|phantom|selenium|puppeteer|playwright|lighthouse|
      pingdom|uptime|monitor|scan|zgrab|masscan|nmap|nuclei|censys|shodan|expanse|facebookexternalhit|
      whatsapp|telegram|discord|slack|preview|feed|rss|ahrefs|semrush|mj12|dotbot|bytespider|gptbot|
      amazonbot|petalbot|yandex|baidu|letsencrypt|let's\sencrypt|validation|^-?$
    }xi
    # Paths only scanners ask for. Counted as bots when they didn't find a page.
    PROBE_PATH = %r{\.(php\d?|aspx?|jsp|cgi|env|git|sql|bak|ini|ya?ml|log)\b|/wp-|/xmlrpc|/cgi-bin|/phpmyadmin|
                    /vendor/|/actuator|/SDK/|/boaform|/HNAP1|/\.aws|/\.ssh|/owa/|/autodiscover}xi

    Request = Struct.new(:time, :host, :service, :path, :method, :status, :type, :ip, :ua, keyword_init: true) do
      def self.from_log(line)
        data = JSON.parse(line[/\{.*\}/m].to_s)
        return unless data["msg"] == "Request"

        new(time: (Time.parse(data["time"]) rescue nil), host: data["host"].to_s, service: data["service"].to_s,
            path: data["path"].to_s, method: data["method"].to_s, status: data["status"].to_i,
            type: data["resp_content_type"].to_s, ip: data["client_addr"].to_s, ua: data["user_agent"].to_s)
      rescue JSON::ParserError
        nil
      end

      def bot? = ua.strip.match?(BOT_UA) || probe?
      def probe? = status >= 400 && path.match?(PROBE_PATH)
      def page_view? = !bot? && %w[GET HEAD].include?(method) && (200..399).cover?(status) && type.start_with?("text/html")

      # "Googlebot", "curl", "HeadlessChrome": the word in the user agent that gave it away.
      def bot_name
        return "(no user agent)" if ua.strip.empty? || ua.strip == "-"

        hit = ua.match(BOT_UA) or return "scanner"
        before = hit.pre_match[/[\w.-]*\z/]
        after = hit.post_match[/\A[\w.-]*/]
        "#{before}#{hit[0]}#{after}"
      end
    end

    # One row per site.
    Row = Struct.new(:site, :host, :requests, :page_views, :visitors, :bot_requests, :bots, :pages, :probes,
                     keyword_init: true) do
      def to_h = super.merge(bots: bots.to_h, pages: pages.to_h, probes: probes.to_h)
    end

    attr_reader :requests

    def initialize(requests)
      @requests = requests.compact
    end

    # Reads kamal-proxy's log over ssh. seconds: how far back to look.
    def self.fetch(remote, config, seconds)
      cmd = "docker logs --since #{seconds.to_i}s #{Shellwords.escape(config.proxy_container)} 2>&1 | " \
            "grep -F '\"msg\":\"Request\"'"
      res = remote.run("sh", "-c", cmd, allow_fail: true)
      new(res.out.lines.map { |l| Request.from_log(l) })
    end

    # "24h", "7d", "90m" → seconds
    def self.parse_window(text)
      m = text.to_s.strip.match(/\A(\d+)\s*([mhd])\z/i) or raise Error, "Can't read #{text.inspect}; use e.g. 90m, 24h or 7d"
      m[1].to_i * { "m" => 60, "h" => 3600, "d" => 86_400 }[m[2].downcase]
    end

    def first_time = requests.filter_map(&:time).min

    # Requests that weren't for any site: someone hitting the server's IP, or a host nothing serves.
    def unrouted = requests.select { |r| r.service.empty? }

    def rows(name: nil)
      # The dashboard's own requests are the counter reporting visits, not visitors.
      routed = requests.reject { |r| r.service.empty? || r.service == AnalyticsService::SERVICE }
      groups = routed.group_by(&:service)
      if name
        groups.select! do |service, list|
          host = list.first.host
          [service, service.delete_prefix(Site::SERVICE_PREFIX), host, host.split(".").first].include?(name.to_s.downcase)
        end
      end
      groups.map do |service, list|
        people = list.reject(&:bot?)
        views = people.select(&:page_view?)
        bots = list.select(&:bot?)
        Row.new(site: service.delete_prefix(Site::SERVICE_PREFIX), host: list.first.host, requests: list.size,
                page_views: views.size, visitors: views.map(&:ip).uniq.size, bot_requests: bots.size,
                bots: tally(bots.map(&:bot_name)), pages: tally(views.map(&:path)),
                probes: tally(list.select(&:probe?).map(&:path)))
      end.sort_by { |r| [-r.page_views, -r.requests] }
    end

    private

    def tally(list) = list.tally.sort_by { |k, n| [-n, k] }
  end
end
