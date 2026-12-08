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

      # Payliance caps the echeck UniqueTranId at 50 characters.
      UNIQUE_TRAN_ID_MAX = 50

      # SecCode defaults by account holder type. A consumer (personal) account
      # debits as PPD; a business account debits as CCD and carries CompanyName.
      SEC_CODE_DEFAULT_CONSUMER = 'PPD'
      SEC_CODE_DEFAULT_BUSINESS = 'CCD'

      # The two RCC (remotely created check) SecCodes. Both authenticate with the
      # RCC location key (see select_key).
      RCC_SEC_CODES = %w[IC2 ICL].freeze

      # Options forwarded verbatim to the echeck/debit body when present. SecCode,
      # CompanyName and OrigSecCode are derived separately (they depend on the
      # SecCode / account type), so they are not listed here.
      ECHECK_DEBIT_OPTIONS = {
        custom_descriptor: 'customDescriptor',
        is_same_day: 'IsSameDay',
        future_date: 'FutureDate',
        micro_entry: 'MicroEntry',
        web_type: 'WebType',
        check_number: 'CheckNumber'
      }.freeze

      # Card transactionStatus values. COMPLETED / PARTIAL_COMPLETED are approved;
      # ERROR / FAILED / PARTIAL_FAILED are declined; UNKNOWN and "Authorized
      # Incomplete" are not yet final and map to a pending (recoverable) result.
      CARD_SUCCESS_STATUSES = %w[COMPLETED PARTIAL_COMPLETED].freeze
      CARD_FAILURE_STATUSES = %w[ERROR FAILED PARTIAL_FAILED].freeze
      CARD_PENDING_STATUSES = ['UNKNOWN', 'Authorized Incomplete'].freeze

      # The bank (ACH) ValidationCode that means the debit was accepted for
      # processing. ACH clears asynchronously, so an accepted debit is a success
      # that is still pending settlement.
      BANK_ACCEPTED_VALIDATION_CODE = 1

      # ISO-8583 style response codes (Payliance "code" / "networkResponse") mapped
      # to the closest ActiveMerchant STANDARD_ERROR_CODE. The original Payliance
      # code and message are always kept in the response params. These tables are
      # deliberately small and easy to extend: the full network-response and
      # R01-R99 tables are still open items.
      ISO_ERROR_CODES = {
        '05' => :card_declined,
        '51' => :card_declined,
        '54' => :expired_card,
        '14' => :invalid_number,
        '41' => :pickup_card,
        '43' => :pickup_card,
        '59' => :processing_error,
        '91' => :processing_error,
        '96' => :processing_error
      }.freeze

      # ACH ValidationCodes mapped to STANDARD_ERROR_CODE. 33 is a duplicate
      # transaction; 21 is an invalid Fed ACH routing; 38 is an unauthorized SEC
      # type; -1 is a request validation failure. None are retryable except by
      # correcting the request.
      ACH_ERROR_CODES = {
        '33' => :processing_error,
        '21' => :processing_error,
        '38' => :processing_error,
        '-1' => :processing_error
      }.freeze

      # Message-text fragments that map to :processing_error when Payliance reports
      # an error without a code the tables above recognise. A card refund against an
      # unsettled sale ("...has not been settled") is a transaction-state error the
      # caller can retry as a void, so it maps here too.
      PROCESSING_ERROR_KEYWORDS = [
        'duplicate', 'processing error', 'invalid request', 'validation',
        'invalid transaction state', 'not found', 'not been settled', 'not settled'
      ].freeze

      # The credential sets a transaction can originate from. Encoded into the
      # authorization string so void/refund/retrieve reuse the processing key.
      # IC2 and ICL both encode as 'rcc'.
      CREDENTIAL_SETS = %w[card1 card2 ach rcc].freeze

      # The character that separates the fields of the authorization string.
      AUTHORIZATION_DELIMITER = '|'

      # A Payliance card transactionId is a 36-character GUID. Follow-on card
      # operations address the transaction by transactionId when the stored
      # reference is a GUID, else by the merchant uniqueRef.
      GUID_LENGTH = 36

      # echeck/retrieve Status values. 16 is settled (success); 1/8/24 are
      # failures; 32 is voided; 2/4 are still pending. success? follows the ACH
      # status only — the NACHA ReturnCode is parsed as additional params and
      # never changes the status-driven result.
      ACH_RETRIEVE_SUCCESS_STATUSES = [16].freeze
      ACH_RETRIEVE_FAILURE_STATUSES = [1, 8, 24].freeze
      ACH_RETRIEVE_VOIDED_STATUSES = [32].freeze
      ACH_RETRIEVE_PENDING_STATUSES = [2, 4].freeze

      # Gateway-level reporting windows must span less than 24 hours. A window of
      # 24 hours or longer is rejected before any HTTP call.
      REPORT_WINDOW_LIMIT_SECONDS = 24 * 60 * 60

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

      # Charges a card or debits a bank account. A Check routes to the ACH/RCC
      # echeck/debit endpoint; anything else is treated as a card sale.
      def purchase(money, payment, options = {})
        return echeck_debit(money, payment, options) if payment.is_a?(Check)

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

      # Funds (pays out to) a card or a bank account. A card is funded via
      # card/fund; a bank account is credited via echeck/credit. RCC credit
      # (options[:sec_code] IC2/ICL) is not supported and is rejected.
      def credit(money, payment, options = {})
        return echeck_credit(money, payment, options) if payment.is_a?(Check)

        post = {}
        add_unique_ref(post, options)
        add_card(post, payment)
        add_amount(post, money, options)
        add_memo(post, options)

        commit('api/v1/card/fund', :card, post, options)
      end

      # Voids a prior card sale or bank debit. The authorization string carries the
      # originating credential set, Payliance id and merchant reference, so the
      # correct endpoint and processing key are reused automatically. A card fund
      # cannot be voided. A malformed or foreign authorization yields a clear
      # failure rather than an exception.
      def void(authorization, options = {})
        parsed = parse_authorization(authorization)
        return unparseable_authorization_response unless parsed

        if card_set?(parsed[:set])
          return failure_response('A card fund cannot be voided') if parsed[:action] == 'fund'

          post = {}
          add_card_reference(post, parsed)
          commit('api/v1/card/void', :card, post, key_options_for_set(parsed[:set]))
        else
          post = { 'AuthorizationId' => parsed[:payliance_id] }
          commit('api/v1/echeck/void', :check, post, key_options_for_set(parsed[:set]))
        end
      end

      # Refunds a prior card sale or bank debit. Card refunds accept an optional
      # partial amount and address the transaction by transactionId when the stored
      # reference is a GUID, else by uniqueRef. ACH refunds are full-amount only and
      # addressed by AuthorizationId; a card fund cannot be refunded and an ACH
      # credit is not refundable. A "has not been settled" card-refund response is
      # reported as a transaction-state error so the caller can retry as a void.
      def refund(money, authorization, options = {})
        parsed = parse_authorization(authorization)
        return unparseable_authorization_response unless parsed

        if card_set?(parsed[:set])
          return failure_response('A card fund cannot be refunded') if parsed[:action] == 'fund'

          post = {}
          add_card_reference(post, parsed)
          post['amount'] = localized_amount(money, options[:currency] || currency(money)) unless money.nil?
          commit('api/v1/card/refund', :card, post, key_options_for_set(parsed[:set]))
        else
          return failure_response('An ACH credit is not refundable') if parsed[:action] == 'credit'

          # ACH refund is full-amount only: no CheckAmount override is sent.
          post = { 'AuthorizationId' => parsed[:payliance_id] }
          commit('api/v1/echeck/refund', :check, post, key_options_for_set(parsed[:set]))
        end
      end

      # Retrieves the current state of a prior transaction. Card transactions are
      # retrieved via card/retrieve (by transactionId/uniqueRef); bank transactions
      # via echeck/retrieve (by AuthorizationId/UniqueTranId), where the ACH Status
      # drives success? and the NACHA ReturnCode is parsed into params.
      def retrieve(authorization, options = {})
        parsed = parse_authorization(authorization)
        return unparseable_authorization_response unless parsed

        if card_set?(parsed[:set])
          post = {}
          add_card_reference(post, parsed)
          commit('api/v1/card/retrieve', :card, post, key_options_for_set(parsed[:set]))
        else
          post = {}
          post['AuthorizationId'] = parsed[:payliance_id] if parsed[:payliance_id].present?
          post['UniqueTranId'] = parsed[:merchant_ref] if parsed[:merchant_ref].present?
          commit('api/v1/echeck/retrieve', :check, post, key_options_for_set(parsed[:set]))
        end
      end

      # Gateway-level reporting: queries card chargebacks over a window shorter than
      # 24 hours. Paging is driven by options[:page_id] (sent as pageId). The raw
      # rows are returned unmodified. A window of 24 hours or longer raises
      # ArgumentError.
      def query_chargebacks(start_time, end_time, options = {})
        validate_report_window!(start_time, end_time)

        post = {
          'startTime' => format_report_time(start_time),
          'endTime' => format_report_time(end_time)
        }
        post['pageId'] = options[:page_id] if options[:page_id]

        commit_report('api/v1/card/querychargebacks', :card, post, options)
      end

      # Gateway-level reporting: queries ACH returns over a window shorter than 24
      # hours. The first call (no options[:page_id]) opts into paged results with
      # Paging PAGED; subsequent calls address a page with PageId. The raw rows are
      # returned unmodified — no NACHA R-code mapping is applied here (that belongs
      # to echeck/retrieve). A window of 24 hours or longer raises ArgumentError.
      def query_returns(start_time, end_time, options = {})
        validate_report_window!(start_time, end_time)

        post = {
          'StartTime' => format_report_time(start_time),
          'EndTime' => format_report_time(end_time)
        }
        if options[:page_id]
          post['PageId'] = options[:page_id]
        else
          post['Paging'] = 'PAGED'
        end

        commit_report('api/v1/echeck/queryreturns', :check, post, options)
      end

      # Payliance transcripts can be scrubbed of keys, PAN, CVV and bank numbers.
      def supports_scrubbing?
        true
      end

      # Removes the Bearer secret key, the raw PAN, the CVV and the bank routing and
      # account numbers from a transcript. PCI-scope data must never be persisted.
      def scrub(transcript)
        transcript.
          gsub(/(Authorization: Bearer )[^\\\s]+/, '\1[REDACTED]').
          gsub(/(\\\"cardNumber\\\":\\\")\d+/, '\1[REDACTED]').
          gsub(/(\\\"securityCode\\\":\\\")\d+/, '\1[REDACTED]').
          gsub(/(\\\"Routing\\\":\\\")\d+/, '\1[REDACTED]').
          gsub(/(\\\"AccountNumber\\\":\\\")\d+/, '\1[REDACTED]')
      end

      private

      # Credits (pays out to) a bank account via echeck/credit. RCC credit is not
      # supported.
      def echeck_credit(money, check, options)
        return failure_response('RCC credit is not supported') if RCC_SEC_CODES.include?(options[:sec_code])

        post = {}
        add_echeck_core(post, money, check, options)
        sec_code = sec_code_for(check, options)
        post['SecCode'] = sec_code
        add_company_name(post, sec_code, check, options)

        commit('api/v1/echeck/credit', :check, post, options)
      end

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

      # Debits a bank account via the ACH/RCC echeck/debit endpoint. The SecCode
      # is resolved from options[:sec_code] (or the account-type default), and the
      # required fields for the SecCodes whose option keys we know are enforced
      # before any HTTP call. The Bearer key is selected per transaction by
      # select_key, which reads options[:sec_code] directly (IC2/ICL select the
      # RCC key).
      def echeck_debit(money, check, options = {})
        sec_code = sec_code_for(check, options)
        validate_sec_code_fields!(sec_code, check, options)

        post = {}
        add_echeck_core(post, money, check, options)
        post['SecCode'] = sec_code
        add_company_name(post, sec_code, check, options)
        add_orig_sec_code(post, sec_code, options)
        add_echeck_options(post, options)

        commit('api/v1/echeck/debit', :check, post, options)
      end

      # Core echeck/debit fields. An amount of 0.00 is a pre-note; it is sent
      # as CheckAmount "0.00" (no separate flag).
      def add_echeck_core(post, money, check, options)
        post['UniqueTranId'] = truncate(options[:order_id], UNIQUE_TRAN_ID_MAX) || SecureRandom.hex(16)
        post['Routing'] = check.routing_number
        post['AccountNumber'] = check.account_number
        post['CheckAmount'] = localized_amount(money, options[:currency] || currency(money))
        post['AccountType'] = check.account_type
        post['FirstName'] = check.first_name
        post['LastName'] = check.last_name
      end

      # The SecCode sent with the debit: the caller's options[:sec_code] when
      # given (configurable per request, unrecognised values pass through), else
      # the account-type default (PPD consumer / CCD business).
      def sec_code_for(check, options)
        return options[:sec_code] if options[:sec_code].present?

        business_account?(check) ? SEC_CODE_DEFAULT_BUSINESS : SEC_CODE_DEFAULT_CONSUMER
      end

      def business_account?(check)
        check.account_holder_type.to_s == 'business'
      end

      # Enforces the required fields before any HTTP call, only for the SecCodes
      # whose option keys the gateway knows. Unrecognised SecCodes are not gated
      # and pass through to Payliance. Raises ArgumentError naming the missing
      # field, consistent with the requires! convention in gateway.rb.
      def validate_sec_code_fields!(sec_code, check, options)
        case sec_code
        when 'WEB'
          raise ArgumentError, 'WEB SecCode requires WebType (S single entry or R recurring)' if options[:web_type].blank?
        when 'BOC', 'ICL'
          raise ArgumentError, "#{sec_code} SecCode requires OrigSecCode" if options[:orig_sec_code].blank?
        when 'IC2'
          raise ArgumentError, 'IC2 SecCode requires FirstName' if check.first_name.blank?
        end
      end

      # CompanyName is added for CCD debits. It defaults to the business
      # account's name; it is a pass-through field, not a validated requirement.
      def add_company_name(post, sec_code, check, options)
        return unless sec_code == SEC_CODE_DEFAULT_BUSINESS

        company = options[:company_name].presence || check.name.presence
        post['CompanyName'] = company if company
      end

      # OrigSecCode is required for BOC and ICL debits (validated above).
      def add_orig_sec_code(post, sec_code, options)
        post['OrigSecCode'] = options[:orig_sec_code] if %w[BOC ICL].include?(sec_code)
      end

      def add_echeck_options(post, options)
        ECHECK_DEBIT_OPTIONS.each do |option_key, field|
          value = options[option_key]
          post[field] = value unless value.nil?
        end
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

      # Rejects a reporting window of 24 hours or longer before any HTTP call,
      # consistent with the requires! -> ArgumentError convention in gateway.rb.
      def validate_report_window!(start_time, end_time)
        window = (end_time - start_time).to_f.abs
        raise ArgumentError, 'Reporting window must be shorter than 24 hours' if window >= REPORT_WINDOW_LIMIT_SECONDS
      end

      # Formats a reporting window bound as an ISO-8601 timestamp when possible.
      def format_report_time(time)
        time.respond_to?(:iso8601) ? time.iso8601 : time.to_s
      end

      # Commits a reporting request. Unlike commit, the parsed response rows are
      # returned verbatim: no reference echoing, outcome mapping or R-code
      # interpretation is applied.
      def commit_report(action, payment_type, post, options = {})
        response = parse(ssl_post(url(action), post_data(post), headers(payment_type, options)))

        Response.new(
          response['successful'] != false,
          message_from(response),
          response,
          test: test?
        )
      end

      def commit(action, payment_type, post, options = {})
        response = parse(ssl_post(url(action), post_data(post), headers(payment_type, options)))
        # Echo the merchant references we sent so a caller can retrieve the
        # transaction by the generated reference even when the response omits it.
        response['uniqueRef'] ||= post['uniqueRef'] if post['uniqueRef']
        response['UniqueTranId'] ||= post['UniqueTranId'] if post['UniqueTranId']
        add_partial_amounts(response, post)

        outcome = outcome_from(action, payment_type, response, options)

        Response.new(
          outcome[:success],
          message_from(response),
          response,
          authorization: build_authorization(action, payment_type, options, response),
          test: test?,
          error_code: outcome[:error_code],
          pending: outcome[:pending],
          avs_result: { code: response['avsResponse'] },
          cvv_result: response['securityResponse']
        )
      rescue ActiveMerchant::ResponseError => e
        # A 403 is a configuration / authentication problem, not a recoverable
        # timeout. Any other ResponseError, and every ConnectionError, is treated
        # like a timeout: a pending result the caller can resolve with retrieve.
        return config_error_response(e) if response_error_status(e) == '403'

        pending_response(post, e)
      rescue ActiveMerchant::ConnectionError => e
        pending_response(post, e)
      end

      # Resolves the success / pending / error-code outcome for a committed
      # response. verify keeps its own network-response rule; card sales map on
      # transactionStatus; bank debits map on ValidationCode.
      def outcome_from(action, payment_type, response, options)
        return verify_outcome(response, options) if action.to_s.end_with?('verify')
        return ach_retrieve_outcome(response) if action.to_s.end_with?('retrieve') && bank_payment?(payment_type)
        return bank_outcome(response) if bank_payment?(payment_type)

        card_outcome(response)
      end

      # echeck/retrieve result mapping. success? follows the ACH Status only: 16 is
      # a settled success; 2/4 are pending; 32 is voided; everything else (1/8/24
      # and any other) is a failure. The NACHA ReturnCode is parsed into
      # params['return_code'] as additional information and never changes success?.
      def ach_retrieve_outcome(response)
        interpret_return_code(response)
        status = response['Status']

        if ACH_RETRIEVE_SUCCESS_STATUSES.include?(status)
          { success: true, pending: false, error_code: nil }
        elsif ACH_RETRIEVE_PENDING_STATUSES.include?(status)
          mark_pending(response)
          { success: false, pending: true, error_code: nil }
        elsif ACH_RETRIEVE_VOIDED_STATUSES.include?(status)
          response['voided'] = true
          { success: false, pending: false, error_code: nil }
        elsif ACH_RETRIEVE_FAILURE_STATUSES.include?(status)
          { success: false, pending: false, error_code: bank_error_code(response) }
        else
          # Any other (undocumented) status is treated as a non-recoverable failure.
          { success: false, pending: false, error_code: bank_error_code(response) }
        end
      end

      # Copies the NACHA ReturnCode (e.g. R01, R02) into params['return_code']. R01
      # is an insufficient-funds late failure, but this is descriptive only — the
      # status-driven success? is not changed, and no precedence logic is applied.
      def interpret_return_code(response)
        return_code = response['ReturnCode']
        response['return_code'] = return_code if return_code
      end

      def verify_outcome(response, options)
        { success: verify_success?(response, options), pending: false, error_code: nil }
      end

      # Card result mapping. A success requires an approving transactionStatus AND
      # a transactionId; successful=true alone is never treated as approved. A
      # sale/fund response without a transactionId (and not an outright failure) is
      # returned pending so the caller can resolve it with retrieve.
      def card_outcome(response)
        status = response['transactionStatus'].to_s

        if CARD_FAILURE_STATUSES.include?(status)
          return { success: false, pending: false, error_code: card_error_code(response) }
        end

        if response['transactionId'].blank?
          mark_pending(response)
          return { success: false, pending: true, error_code: nil }
        end

        if CARD_SUCCESS_STATUSES.include?(status)
          { success: true, pending: false, error_code: nil }
        else
          # UNKNOWN, "Authorized Incomplete", or any other non-final status.
          mark_pending(response)
          { success: false, pending: true, error_code: nil }
        end
      end

      # Bank (ACH) result mapping. ValidationCode 1 with successful=true is an
      # accepted debit: a success that is still pending settlement, with the
      # AuthorizationId stored for follow-on operations. Any other ValidationCode
      # is a failure carrying the Payliance message.
      def bank_outcome(response)
        if response['ValidationCode'] == BANK_ACCEPTED_VALIDATION_CODE && response['successful'] == true
          mark_pending(response)
          { success: true, pending: true, error_code: nil }
        else
          { success: false, pending: false, error_code: bank_error_code(response) }
        end
      end

      # Surfaces pending=true in the response params (not just the Response#pending
      # flag) so a caller reading params can see the transaction is unresolved.
      def mark_pending(response)
        response['pending'] = true
      end

      # Partial authorization: expose the requested and captured amounts in params.
      def add_partial_amounts(response, post)
        return if response['partialAmount'].nil?

        response['requested_amount'] = post['amount'] || post['CheckAmount']
        response['captured_amount'] = response['partialAmount']
      end

      # A pending, recoverable result carrying the transaction reference, built
      # when ssl_post raises a timeout / connection error.
      def pending_response(post, exception)
        reference = post['uniqueRef'] || post['UniqueTranId']
        params = {
          'pending' => true,
          'uniqueRef' => post['uniqueRef'],
          'UniqueTranId' => post['UniqueTranId'],
          'message' => exception.message
        }.compact
        Response.new(false, exception.message, params, test: test?, authorization: reference, pending: true)
      end

      def config_error_response(exception)
        Response.new(
          false,
          exception.message,
          { 'message' => exception.message },
          test: test?,
          error_code: STANDARD_ERROR_CODE[:config_error]
        )
      end

      def response_error_status(exception)
        exception.response.code.to_s if exception.response.respond_to?(:code)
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
        response['message'] || response['Message'] || response['status']
      end

      # Encodes the authorization string: credential set, originating action token,
      # Payliance id and merchant reference, delimited so void/refund/retrieve can
      # reuse the processing key and address the transaction. IC2/ICL both encode
      # the set as 'rcc'. Modelled on the multi-field split_authorization in
      # forte.rb.
      def build_authorization(action, payment_type, options, response)
        [
          credential_set(payment_type, options),
          action_token(action),
          response['transactionId'] || response['AuthorizationId'],
          response['uniqueRef'] || response['UniqueTranId']
        ].join(AUTHORIZATION_DELIMITER)
      end

      # The credential set that owns the transaction, matching select_key's logic:
      # IC2/ICL -> rcc, card_key 2 -> card2, bank -> ach, else card1.
      def credential_set(payment_type, options)
        return 'rcc' if RCC_SEC_CODES.include?(options[:sec_code])
        return 'card2' if options[:card_key] == 2

        bank_payment?(payment_type) ? 'ach' : 'card1'
      end

      # The short action token for the authorization string (the last path segment),
      # e.g. 'api/v1/card/sale' -> 'sale', 'api/v1/echeck/credit' -> 'credit'.
      def action_token(action)
        action.to_s.split('/').last
      end

      # Parses an authorization string back into its fields. Returns nil for a
      # blank, malformed or foreign authorization (unknown credential set), so the
      # caller can return a clear failure instead of raising.
      def parse_authorization(authorization)
        return nil if authorization.blank?

        set, action, payliance_id, merchant_ref = authorization.to_s.split(AUTHORIZATION_DELIMITER, 4)
        return nil unless CREDENTIAL_SETS.include?(set)

        { set: set, action: action, payliance_id: payliance_id, merchant_ref: merchant_ref }
      end

      def card_set?(set)
        %w[card1 card2].include?(set)
      end

      # Rebuilds the key-selection options for a stored credential set so commit
      # picks the same Bearer key the original transaction used.
      def key_options_for_set(set)
        case set
        when 'card2' then { card_key: 2 }
        when 'rcc' then { sec_code: 'IC2' }
        else {}
        end
      end

      # Addresses a card transaction by transactionId when the stored Payliance id
      # is a 36-character GUID, else by the merchant uniqueRef.
      def add_card_reference(post, parsed)
        if guid?(parsed[:payliance_id])
          post['transactionId'] = parsed[:payliance_id]
        else
          post['uniqueRef'] = parsed[:merchant_ref]
        end
      end

      def guid?(value)
        value.to_s.length == GUID_LENGTH
      end

      # A clear, non-raising failure response for a malformed or foreign
      # authorization string.
      def unparseable_authorization_response
        failure_response('Unable to parse the supplied authorization')
      end

      def failure_response(message)
        Response.new(false, message, { 'message' => message }, test: test?)
      end

      # Maps a card failure to the closest STANDARD_ERROR_CODE, matching first on
      # the ISO response code (code / networkResponse), then on the message text.
      # The original Payliance code and message always remain in params.
      def card_error_code(response)
        code = (response['code'] || response['networkResponse']).to_s
        key = ISO_ERROR_CODES[code] || keyword_error_code(message_from(response))
        STANDARD_ERROR_CODE[key] if key
      end

      # Maps a bank failure to the closest STANDARD_ERROR_CODE, matching first on
      # the ACH ValidationCode, then on the message text.
      def bank_error_code(response)
        key = ACH_ERROR_CODES[response['ValidationCode'].to_s] || keyword_error_code(message_from(response))
        STANDARD_ERROR_CODE[key] if key
      end

      # Message-text fallback for errors Payliance reports without a mapped code.
      def keyword_error_code(message)
        text = message.to_s.downcase
        return :card_declined if text.include?('insufficient funds') || text.include?('do not honor')
        return :expired_card if text.include?('expired')
        return :invalid_number if text.include?('invalid card') || text.include?('invalid number')
        return :processing_error if PROCESSING_ERROR_KEYWORDS.any? { |keyword| text.include?(keyword) }

        nil
      end
    end
  end
end
