require 'net/http'
require 'net/https'
require 'active_merchant/billing/response'

module ActiveMerchant # :nodoc:
  module Billing # :nodoc:
    #
    # == Description
    # The Gateway class is the base class for all ActiveMerchant gateway implementations.
    #
    # The standard list of gateway functions that most concrete gateway subclasses implement is:
    #
    # * <tt>purchase(money, credit_card, options = {})</tt>
    # * <tt>authorize(money, credit_card, options = {})</tt>
    # * <tt>capture(money, authorization, options = {})</tt>
    # * <tt>void(identification, options = {})</tt>
    # * <tt>refund(money, identification, options = {})</tt>
    # * <tt>verify(credit_card, options = {})</tt>
    #
    # Some gateways also support features for storing credit cards:
    #
    # * <tt>store(credit_card, options = {})</tt>
    # * <tt>unstore(identification, options = {})</tt>
    #
    # === Gateway Options
    # The options hash consists of the following options:
    #
    # * <tt>:order_id</tt> - The order number
    # * <tt>:ip</tt> - The IP address of the customer making the purchase
    # * <tt>:customer</tt> - The name, customer number, or other information that identifies the customer
    # * <tt>:invoice</tt> - The invoice number
    # * <tt>:merchant</tt> - The name or description of the merchant offering the product
    # * <tt>:description</tt> - A description of the transaction
    # * <tt>:email</tt> - The email address of the customer
    # * <tt>:currency</tt> - The currency of the transaction.  Only important when you are using a currency that is not the default with a gateway that supports multiple currencies.
    # * <tt>:billing_address</tt> - A hash containing the billing address of the customer.
    # * <tt>:shipping_address</tt> - A hash containing the shipping address of the customer.
    #
    # The <tt>:billing_address</tt>, and <tt>:shipping_address</tt> hashes can have the following keys:
    #
    # * <tt>:name</tt> - The full name of the customer.
    # * <tt>:company</tt> - The company name of the customer.
    # * <tt>:address1</tt> - The primary street address of the customer.
    # * <tt>:address2</tt> - Additional line of address information.
    # * <tt>:city</tt> - The city of the customer.
    # * <tt>:state</tt> - The state of the customer.  The 2 digit code for US and Canadian addresses. The full name of the state or province for foreign addresses.
    # * <tt>:country</tt> - The [ISO 3166-1-alpha-2 code](http://www.iso.org/iso/country_codes/iso_3166_code_lists/english_country_names_and_code_elements.htm) for the customer.
    # * <tt>:zip</tt> - The zip or postal code of the customer.
    # * <tt>:phone</tt> - The phone number of the customer.
    #
    # == Implementing new gateways
    #
    # See the {ActiveMerchant Guide to Contributing}[https://github.com/activemerchant/active_merchant/wiki/Contributing]
    #
    # Abstract base class every concrete payment gateway integration subclasses. It documents the
    # standard transaction API contract and implements only shared infrastructure (self-registration,
    # money/amount normalization, validation and data-shaping helpers); provider-specific logic lives
    # in the subclasses.
    # Layer: Business Logic / Payment Gateway Base
    # Dependencies: PostsData (HTTP transport — lib/active_merchant/posts_data.rb),
    #   CreditCardFormatting (lib/active_merchant/billing/credit_card_formatting.rb),
    #   Versionable (lib/active_merchant/versionable.rb), Base (billing/base.rb for test/live mode),
    #   Response/MultiResponse (billing/response.rb), ActiveMerchant::Country, ActiveMerchant::VERSION
    # State: Reads/writes class-level @@implementations (subclass registry) and @@ua (memoized
    #   user-agent); per-instance @options set at construction.
    # Complexity: Medium
    # AI-Modifiable: Yes
    class Gateway
      include PostsData
      include CreditCardFormatting
      include Versionable

      CREDIT_DEPRECATION_MESSAGE = 'Support for using credit to refund existing transactions is deprecated and will be removed from a future release of ActiveMerchant. Please use the refund method instead.'
      RECURRING_DEPRECATION_MESSAGE = 'Recurring functionality in ActiveMerchant is deprecated and will be removed in a future version. Please contact the ActiveMerchant maintainers if you have an interest in taking ownership of a separate gem that continues support for it.'

      # == Standardized Error Codes
      #
      # :incorrect_number - Card number does not comply with ISO/IEC 7812 numbering standard
      # :invalid_number - Card number was not matched by processor
      # :invalid_expiry_date - Expiry date does not match correct formatting
      # :invalid_cvc - Security codes does not match correct format (3-4 digits)
      # :expired_card - Card number is expired
      # :incorrect_cvc - Security code was not matched by the processor
      # :incorrect_zip - Zip code is not in correct format
      # :incorrect_address - Billing address info was not matched by the processor
      # :incorrect_pin - Card PIN is incorrect
      # :card_declined - Card number declined by processor
      # :processing_error - Processor error
      # :call_issuer - Transaction requires voice authentication, call issuer
      # :pickup_card - Issuer requests that you pickup the card from merchant
      # :test_mode_live_card - Card was declined. Request was in test mode, but used a non test card.
      # :unsupported_feature - Transaction failed due to gateway or merchant
      #                        configuration not supporting a feature used, such
      #                        as network tokenization.

      STANDARD_ERROR_CODE = {
        incorrect_number: 'incorrect_number',
        invalid_number: 'invalid_number',
        invalid_expiry_date: 'invalid_expiry_date',
        invalid_cvc: 'invalid_cvc',
        expired_card: 'expired_card',
        incorrect_cvc: 'incorrect_cvc',
        incorrect_zip: 'incorrect_zip',
        incorrect_address: 'incorrect_address',
        incorrect_pin: 'incorrect_pin',
        card_declined: 'card_declined',
        processing_error: 'processing_error',
        call_issuer: 'call_issuer',
        pickup_card: 'pick_up_card',
        config_error: 'config_error',
        test_mode_live_card: 'test_mode_live_card',
        unsupported_feature: 'unsupported_feature',
        invalid_amount: 'invalid_amount'
      }

      cattr_reader :implementations
      @@implementations = []

      # Registers every subclass in the class-level @@implementations registry when it is defined.
      # State: WRITES @@implementations
      # Complexity: Low
      # AI-Modifiable: Yes
      def self.inherited(subclass)
        super
        @@implementations << subclass
      end

      # Returns a random 32-character hex string suitable for a unique transaction identifier.
      # Dependencies: SecureRandom
      # Complexity: Low
      # AI-Modifiable: Yes
      def generate_unique_id
        SecureRandom.hex(16)
      end

      # The format of the amounts used by the gateway
      # :dollars => '12.50'
      # :cents => '1250'
      class_attribute :money_format
      self.money_format = :dollars

      # The default currency for the transactions if no currency is provided
      class_attribute :default_currency

      # The supported card types for the gateway
      class_attribute :supported_cardtypes
      self.supported_cardtypes = []

      # This default list of currencies without fractions are from https://en.wikipedia.org/wiki/ISO_4217
      class_attribute :currencies_without_fractions, :currencies_with_three_decimal_places
      self.currencies_without_fractions = %w(BIF BYR CLP CVE DJF GNF ISK JPY KMF KRW PYG RWF UGX UYI VND VUV XAF XOF XPF)
      self.currencies_with_three_decimal_places = %w()

      class_attribute :homepage_url
      class_attribute :display_name

      class_attribute :test_url, :live_url

      class_attribute :abstract_class

      self.abstract_class = false

      # The application making the calls to the gateway
      # Useful for things like the PayPal build notation (BN) id fields
      class_attribute :application_id, instance_writer: false
      self.application_id = nil

      attr_reader :options

      # Use this method to check if your gateway of interest supports a credit card of some type
      # Returns true when card_type (coerced to a symbol) is in supported_cardtypes.
      # Complexity: Low
      # AI-Modifiable: Yes
      def self.supports?(card_type)
        supported_cardtypes.include?(card_type.to_sym)
      end

      # Returns the downcased brand string of the source, using #brand when available and
      # falling back to #type.
      # Complexity: Low
      # AI-Modifiable: Yes
      def self.card_brand(source)
        result = source.respond_to?(:brand) ? source.brand : source.type
        result.to_s.downcase
      end

      # Sets the supported country codes for the gateway, validating each against the country list.
      # Dependencies: ActiveMerchant::Country
      # State: WRITES @supported_countries (class instance variable)
      # Raises ActiveMerchant::InvalidCountryCodeError when a code has no matching country.
      # Complexity: Low
      # AI-Modifiable: Yes
      def self.supported_countries=(country_codes)
        country_codes.each do |country_code|
          raise ActiveMerchant::InvalidCountryCodeError, "No country could be found for the country #{country_code}" unless ActiveMerchant::Country.find(country_code)
        end
        @supported_countries = country_codes.dup
      end

      # Returns the gateway's supported country codes, memoizing a copy inherited from the
      # superclass (or an empty array) on first access.
      # State: READS/WRITES @supported_countries
      # Complexity: Low
      # AI-Modifiable: Yes
      def self.supported_countries
        @supported_countries ||= (self.superclass.supported_countries || [])
      end

      # Instance accessor for the class-level supported country codes.
      # Complexity: Low
      # AI-Modifiable: Yes
      def supported_countries
        self.class.supported_countries
      end

      # Instance accessor delegating to the class-level card_brand lookup.
      # Complexity: Low
      # AI-Modifiable: Yes
      def card_brand(source)
        self.class.card_brand(source)
      end

      # Initialize a new gateway.
      #
      # See the documentation for the gateway you will be using to make sure there are no other
      # required options.
      # Complexity: Low
      # AI-Modifiable: Yes
      def initialize(options = {})
        @options = options
      end

      # Are we running in test mode?
      # Returns the :test option when present, otherwise the global Base.test? flag.
      # Dependencies: Base
      # State: READS @options[:test]
      # Complexity: Low
      # AI-Modifiable: Yes
      def test?
        (@options.has_key?(:test) ? @options[:test] : Base.test?)
      end

      # Does this gateway know how to scrub sensitive information out of HTTP transcripts?
      # Base implementation returns false; gateways opt in by overriding.
      # Complexity: Low
      # AI-Modifiable: Yes
      def supports_scrubbing?
        false
      end

      # Removes sensitive data from an HTTP transcript. Base implementation raises; subclasses
      # that return true from supports_scrubbing? must override this.
      # Complexity: Low
      # AI-Modifiable: Yes
      def scrub(transcript)
        raise 'This gateway does not support scrubbing.'
      end

      # Whether the gateway supports network tokenization. Base implementation returns false.
      # Complexity: Low
      # AI-Modifiable: Yes
      def supports_network_tokenization?
        false
      end

      # Copies each of the named fields from options into post when the option value is present.
      # Complexity: Low
      # AI-Modifiable: Yes
      def add_fields_to_post_if_present(post, options, fields)
        fields.each do |field|
          add_field_to_post_if_present(post, options, field)
        end
      end

      # Copies a single field from options into post only when the option value is truthy.
      # Complexity: Low
      # AI-Modifiable: Yes
      def add_field_to_post_if_present(post, options, field)
        post[field] = options[field] if options[field]
      end

      protected # :nodoc: all

      # Coerces the string tokens 'true'/'false'/''/'null' into their Ruby equivalents
      # (true, false, nil, nil); returns the value unchanged otherwise.
      # Complexity: Low
      # AI-Modifiable: Yes
      def normalize(field)
        case field
        when 'true'   then true
        when 'false'  then false
        when ''       then nil
        when 'null'   then nil
        else field
        end
      end

      # Builds and memoizes the JSON User-Agent string reported by the gateway.
      # Dependencies: ActiveMerchant::VERSION
      # State: READS/WRITES @@ua (memoized class variable)
      # Complexity: Low
      # AI-Modifiable: Yes
      def user_agent
        @@ua ||= JSON.dump({
          bindings_version: ActiveMerchant::VERSION,
          lang: 'ruby',
          lang_version: "#{RUBY_VERSION} p#{RUBY_PATCHLEVEL} (#{RUBY_RELEASE_DATE})",
          platform: RUBY_PLATFORM,
          publisher: 'active_merchant'
        })
      end

      # Validates that the XML parses; when it fails, escapes bare ampersands and returns the
      # repaired string so the XML becomes well-formed.
      # Dependencies: REXML
      # Complexity: Low
      # AI-Modifiable: Yes
      def strip_invalid_xml_chars(xml)
        begin
          REXML::Document.new(xml)
        rescue REXML::ParseException
          xml = xml.gsub(/&(?!(?:[a-z]+|#[0-9]+|x[a-zA-Z0-9]+);)/, '&amp;')
        end

        xml
      end

      private # :nodoc: all

      # Derives the gateway's short name from its class name (the portion before "Gateway").
      # Complexity: Low
      # AI-Modifiable: Yes
      def name
        self.class.name.scan(/\:\:(\w+)Gateway/).flatten.first
      end

      # Formats a monetary amount according to money_format, returning either a cents string or
      # a dollars string with two decimals. Passing a Money object (responding to #cents) is
      # deprecated in favour of integer cents; a String amount raises ArgumentError.
      # Dependencies: ActiveMerchant.deprecated
      # Complexity: Medium
      # AI-Modifiable: Yes
      def amount(money)
        return nil if money.nil?

        cents =
          if money.respond_to?(:cents)
            ActiveMerchant.deprecated 'Support for Money objects is deprecated and will be removed from a future release of ActiveMerchant. Please use an Integer value in cents'
            money.cents
          else
            money
          end

        raise ArgumentError, 'money amount must be a positive Integer in cents.' if money.is_a?(String)

        if self.money_format == :cents
          cents.to_s
        else
          sprintf('%.2f', cents.to_f / 100)
        end
      end

      # Returns true when the currency is one of the configured zero-decimal currencies.
      # Complexity: Low
      # AI-Modifiable: Yes
      def non_fractional_currency?(currency)
        self.currencies_without_fractions.include?(currency.to_s)
      end

      # Returns true when the currency is one of the configured three-decimal currencies.
      # Complexity: Low
      # AI-Modifiable: Yes
      def three_decimal_currency?(currency)
        self.currencies_with_three_decimal_places.include?(currency.to_s)
      end

      # Formats an amount with the correct number of decimal places for the given currency,
      # adjusting zero-decimal and three-decimal currencies; other currencies return the
      # default #amount formatting unchanged.
      # Complexity: Medium
      # AI-Modifiable: Yes
      def localized_amount(money, currency)
        amount = amount(money)

        return amount unless non_fractional_currency?(currency) || three_decimal_currency?(currency)

        if non_fractional_currency?(currency)
          if self.money_format == :cents
            sprintf('%.0f', amount.to_f / 100)
          else
            amount.split('.').first
          end
        elsif three_decimal_currency?(currency)
          if self.money_format == :cents
            amount.to_s
          else
            sprintf('%.3f', (amount.to_f / 10))
          end
        end
      end

      # Returns the currency of a Money object, or the gateway's default_currency otherwise.
      # Complexity: Low
      # AI-Modifiable: Yes
      def currency(money)
        money.respond_to?(:currency) ? money.currency : self.default_currency
      end

      # Returns the first max_size characters of value as a string, or nil when value is nil.
      # Complexity: Low
      # AI-Modifiable: Yes
      def truncate(value, max_size)
        return nil unless value

        value.to_s[0, max_size]
      end

      # Splits a full name into [first_name, last_name], treating the final token as the last
      # name and the remainder as the first name; returns [nil, nil] for an empty name.
      # Complexity: Low
      # AI-Modifiable: Yes
      def split_names(full_name)
        names = (full_name || '').split
        return [nil, nil] if names.size == 0

        last_name  = names.pop
        first_name = names.join(' ')
        [first_name, last_name]
      end

      # Normalizes a cardholder name by forcing UTF-8, stripping emoji and emoticons,
      # transliterating to ASCII, and removing remaining non-word characters.
      # Dependencies: I18n
      # Complexity: Low
      # AI-Modifiable: Yes
      def format_name(str = '')
        return nil unless str.respond_to?(:force_encoding)

        str = str.force_encoding('utf-8').encode
        emoji_regex = /[\u{1f600}-\u{1f64f}\u{2702}-\u{27b0}\u{1f680}-\u{1f6ff}\u{24C2}-\u{1F251}\u{1f300}-\u{1f5ff}]/
        emoticon_regex = /[:;=8xX]-?[)(DPpO3]/
        str = str.gsub(emoji_regex, '').gsub(emoticon_regex, '').strip
        I18n.transliterate(str).gsub(/[^\w\s]/, '')
      end

      # Splits a full address into [number, street], taking the first token as the number and
      # the remainder as the street; returns [nil, nil] for an empty address.
      # Complexity: Low
      # AI-Modifiable: Yes
      def split_address(full_address)
        address_parts = (full_address || '').split
        return [nil, nil] if address_parts.size == 0

        number = address_parts.shift
        street = address_parts.join(' ')
        [number, street]
      end

      # Enforces required parameters on hash. Each param may be a key (required present) or an
      # Array of [key, *allowed_values] (required present and one of the allowed values).
      # Raises ArgumentError when a parameter is missing or has a disallowed value.
      # Complexity: Medium
      # AI-Modifiable: Yes
      def requires!(hash, *params)
        params.each do |param|
          if param.is_a?(Array)
            raise ArgumentError.new("Missing required parameter: #{param.first}") unless hash.has_key?(param.first)

            valid_options = param[1..-1]
            raise ArgumentError.new("Parameter: #{param.first} must be one of #{valid_options.to_sentence(words_connector: 'or')}") unless valid_options.include?(hash[param.first])
          else
            raise ArgumentError.new("Missing required parameter: #{param}") unless hash.has_key?(param)
          end
        end
      end
    end
  end
end
