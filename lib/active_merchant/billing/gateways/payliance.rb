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

      # Options forwarded verbatim to the card/sale body when present. The caller
      # supplies the ActiveMerchant-style snake_case option; the value maps to the
      # Payliance request field name.
      CARD_SALE_OPTIONS = {
        first_payment: 'firstPayment',
        payment_series: 'paymentSeries',
        partial: 'partial',
        transaction_type: 'transactionType',
        network_id: 'networkId',
        recurring_type: 'recurringType',
        soft_descriptor: 'softDescriptor',
        convenience_fee: 'convenienceFee'
      }.freeze

      # Payliance caps uniqueRef at 20 characters.
      UNIQUE_REF_MAX = 20

      # networkResponse values Payliance returns for an approved card verify.
      VERIFY_APPROVED_NETWORK_RESPONSES = %w[00 85].freeze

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

      # Charges a card. POSTs to api/v1/card/sale.
      def purchase(money, payment, options = {})
        post = {}
        add_unique_ref(post, options)
        add_card(post, payment)
        add_amount(post, money, options)
        add_memo(post, options)
        add_address(post, options)
        add_card_sale_options(post, options)

        commit('api/v1/card/sale', :card, post, options)
      end

      # Verifies a card without charging it. POSTs to api/v1/card/verify.
      def verify(payment, options = {})
        post = {}
        add_card(post, payment)
        add_verify_fields(post, options)

        commit('api/v1/card/verify', :card, post, options)
      end

      private

      # Builds the Payliance uniqueRef: the caller's order_id truncated to the
      # 20-character cap, or a freshly generated 20-character reference when no
      # order_id is supplied. commit echoes the final value back into the
      # response params so a caller can retrieve the transaction by it.
      def add_unique_ref(post, options)
        post['uniqueRef'] = unique_ref(options)
      end

      def unique_ref(options)
        truncate(options[:order_id], UNIQUE_REF_MAX) || SecureRandom.hex(UNIQUE_REF_MAX / 2)
      end

      # Raw card fields shared by card/sale and card/verify. securityCode is
      # omitted when the card carries no verification value.
      def add_card(post, card)
        post['cardNumber'] = card.number
        post['expirationDate'] = expdate(card) # MMYY
        post['securityCode'] = card.verification_value if card.verification_value.present?
        post['firstName'] = card.first_name
        post['lastName'] = card.last_name
      end

      # Decimal major-unit amount (money_format :dollars), e.g. "10.00".
      def add_amount(post, money, options)
        post['amount'] = localized_amount(money, options[:currency] || currency(money))
      end

      def add_memo(post, options)
        memo = options[:memo] || options[:description]
        post['memo'] = memo if memo.present?
      end

      # Optional AVS/contact fields. Empty fields are omitted; phone is reduced
      # to digits only.
      def add_address(post, options)
        address = options[:billing_address] || options[:address]
        return unless address

        post['address1'] = address[:address1] if address[:address1].present?
        post['city'] = address[:city] if address[:city].present?
        post['state'] = address[:state] if address[:state].present?
        post['zipCode'] = address[:zip] if address[:zip].present?
        post['phone'] = address[:phone].to_s.gsub(/\D/, '') if address[:phone].present?
      end

      def add_card_sale_options(post, options)
        CARD_SALE_OPTIONS.each do |option_key, field|
          value = options[option_key]
          post[field] = value unless value.nil?
        end
      end

      # card/verify requires a zip code; securityCode and acctNameMatch are
      # optional.
      def add_verify_fields(post, options)
        address = options[:billing_address] || options[:address] || {}
        zip = address[:zip] || options[:zip_code] || options[:zip]
        raise ArgumentError, 'verify requires a billing address zip code' if zip.blank?

        post['zipCode'] = zip
        post['acctNameMatch'] = options[:acct_name_match] unless options[:acct_name_match].nil?
      end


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
        # Echo the uniqueRef we sent so a caller can retrieve the transaction by
        # the generated reference even when the response omits it.
        response['uniqueRef'] ||= post['uniqueRef'] if post['uniqueRef']

        success = success_from(action, response, options)

        Response.new(
          success,
          message_from(response),
          response,
          authorization: authorization_from(response),
          test: test?,
          error_code: error_code_from(success, response)
        )
      end

      def success_from(action, response, options = {})
        return verify_success?(response, options) if action.to_s.end_with?('verify')

        response['successful'] == true
      end

      # card/verify approves only when Payliance reports success with an approving
      # networkResponse (00 or 85). A Credit card is rejected when the caller opts
      # out with reject_credit_cards, and a verify fails when the sale or fund
      # check is Not Enabled.
      def verify_success?(response, options)
        return false unless response['successful'] == true
        return false unless VERIFY_APPROVED_NETWORK_RESPONSES.include?(response['networkResponse'].to_s)
        return false if options[:reject_credit_cards] && response['verifyType'] == 'Credit'
        return false if response['verifySale'] == 'Not Enabled' || response['verifyFund'] == 'Not Enabled'

        true
      end

      def message_from(response)
        response['message'] || response['status']
      end

      def authorization_from(response)
        response['transactionId'] || response['uniqueRef']
      end

      def error_code_from(success, response)
        response['code'] unless success
      end
    end
  end
end
