module ActiveMerchant # :nodoc:
  module Billing # :nodoc:
    # Payliance gateway adapter. Handles card, ACH and RCC traffic for IXOPAY
    # (initiative PBP-1551). Each merchant location authenticates with its own
    # Bearer secret key, selected per transaction by select_key.
    class PaylianceGateway < Gateway
      self.test_url = 'https://staging.api.payliance.com'
      self.live_url = 'https://api.payliance.com'

      self.supported_countries = %w[US]
      self.default_currency = 'USD'
      self.supported_cardtypes = %i[visa master american_express discover]

      self.homepage_url = 'https://www.payliance.com/'
      self.display_name = 'Payliance'

      # Payliance expects amounts in decimal major units (e.g. "10.00"), not cents.
      self.money_format = :dollars

      # Payliance can take longer than the ActiveMerchant defaults to answer;
      # raise the connection timeouts to 60s. These remain overridable per
      # instance because they are PostsData class_attributes.
      self.open_timeout = 60
      self.read_timeout = 60

      def initialize(options = {})
        requires!(options, :card_secret_key, :ach_secret_key)
        @card_secret_key = options[:card_secret_key]
        @ach_secret_key = options[:ach_secret_key]
        # Optional: a second card location key and an RCC (remotely created
        # check) key. Absent keys fall back per select_key.
        @card_secret_key2 = options[:card_secret_key2]
        @rcc_secret_key = options[:rcc_secret_key]
        super
      end

      private

      # Selects the Bearer secret key of the merchant location that owns the
      # transaction. RCC (IC2/ICL) debits use the RCC key, falling back to the
      # ACH key when no RCC key is configured; a second card location is chosen
      # with options[:card_key] == 2; bank-account transactions use the ACH key;
      # the default is the primary card key for card transactions and the ACH
      # key for bank transactions.
      def select_key(payment_type, options = {})
        return @rcc_secret_key || @ach_secret_key if %w[IC2 ICL].include?(options[:sec_code])
        return @card_secret_key2 if options[:card_key] == 2

        bank_payment?(payment_type) ? @ach_secret_key : @card_secret_key
      end

      # True for bank-account (Check) payment types.
      def bank_payment?(payment_type)
        %w[check ach].include?(payment_type.to_s)
      end

      # Builds the full request URL for an action, selecting the staging host in
      # test mode and the live host in production.
      def url(action)
        base = test? ? test_url : live_url
        "#{base}/#{action}"
      end

      # Bearer-per-location authentication headers for the request.
      def headers(payment_type, options = {})
        {
          'Authorization' => "Bearer #{select_key(payment_type, options)}",
          'Content-Type' => 'application/json'
        }
      end

      def parse(body)
        return {} if body.nil? || body.empty?

        JSON.parse(body)
      end

      def post_data(post)
        post.to_json
      end

      def commit(action, payment_type, post, options = {})
        response = parse(ssl_post(url(action), post_data(post), headers(payment_type, options)))

        Response.new(
          success_from(response),
          message_from(response),
          response,
          authorization: authorization_from(response),
          test: test?,
          error_code: error_code_from(response)
        )
      end

      def success_from(response)
        response['successful'] == true
      end

      def message_from(response)
        response['message'] || response['status']
      end

      def authorization_from(response)
        response['transactionId'] || response['uniqueRef']
      end

      def error_code_from(response)
        response['code'] unless success_from(response)
      end
    end
  end
end
