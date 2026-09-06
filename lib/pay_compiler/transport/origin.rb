# frozen_string_literal: true

require "ipaddr"
require "uri"

module PayCompiler
  module Transport
    class Invalid < ArgumentError; end

    # A network origin with deliberately stricter parsing than URI::Generic.
    # The same canonical form is embedded in MIR and compared by generated
    # runtimes, so spelling tricks cannot turn an approved host into another
    # connection target.
    Origin = Data.define(:scheme, :host, :port) do
      HOST_LABEL = /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/

      class << self
        def parse(value, https_only: true)
          uri = value.is_a?(URI::Generic) ? value : URI.parse(value.to_s)
          scheme = uri.scheme.to_s.downcase
          raise Invalid, "URL must be absolute HTTP(S)" unless %w[http https].include?(scheme) && uri.absolute?
          raise Invalid, "URL must use HTTPS" if https_only && scheme != "https"
          raise Invalid, "URL must not contain user information" if uri.userinfo

          host = canonical_host(uri.hostname)
          port = Integer(uri.port)
          raise Invalid, "URL port is outside 1..65535" unless port.between?(1, 65_535)

          new(scheme:, host:, port:)
        rescue URI::InvalidURIError, URI::InvalidComponentError, TypeError, ArgumentError => error
          raise error if error.is_a?(Invalid)

          raise Invalid, "URL has no unambiguous origin"
        end

        def canonical_host(value)
          host = value.to_s
          raise Invalid, "URL host is missing" if host.empty?
          raise Invalid, "URL host must be ASCII" unless host.ascii_only?
          raise Invalid, "URL host has an ambiguous trailing dot" if host.end_with?(".")
          raise Invalid, "URL host contains an IPv6 zone identifier" if host.include?("%")

          ip = parse_ip(host)
          return canonical_ip(host, ip) if ip

          normalized = host.downcase
          raise Invalid, "numeric host must use canonical dotted IPv4" if normalized.match?(/\A[0-9.]+\z/)

          labels = normalized.split(".", -1)
          unless normalized.bytesize <= 253 && labels.all? { |label| HOST_LABEL.match?(label) }
            raise Invalid, "URL host is not a canonical DNS name"
          end

          normalized
        end

        def parse_ip(host)
          IPAddr.new(host)
        rescue IPAddr::InvalidAddressError
          nil
        end

        def canonical_ip(original, ip)
          if ip.ipv4?
            octets = original.split(".", -1)
            canonical = ip.to_s
            valid = octets.length == 4 && octets.all? { |part| part.match?(/\A(?:0|[1-9]\d{0,2})\z/) } &&
              octets.map { |part| Integer(part, 10) }.all? { |part| part <= 255 } && canonical == octets.join(".")
            raise Invalid, "IPv4 host is not in canonical dotted-decimal form" unless valid

            canonical
          else
            raise Invalid, "IPv4-mapped IPv6 hosts are ambiguous" if ip.ipv4_mapped?

            ip.to_s.downcase
          end
        end
      end

      def canonical
        rendered_host = host.include?(":") ? "[#{host}]" : host
        default_port = scheme == "https" ? 443 : 80
        "#{scheme}://#{rendered_host}#{port == default_port ? '' : ":#{port}"}"
      end

      def loopback?
        return true if host == "localhost"

        self.class.parse_ip(host)&.loopback? || false
      end
    end
  end
end
