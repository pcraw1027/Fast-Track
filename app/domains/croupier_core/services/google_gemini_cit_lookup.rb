require 'net/http'
require 'uri'
require 'json'

module Domains
  module CroupierCore
    # Module for generating company data using Google Gemini AI
    module GoogleGeminiCitLookup

      
      def self.generate_company_data(company_name:, brick_title:)
        raise ArgumentError, "Company name required" if company_name.blank?
        # Step 1: Specify the AI model to use
        model = 'gemini-3.5-flash-lite'

        # Step 2: Build the endpoint URL
        endpoint = URI(
          "https://generativelanguage.googleapis.com/v1beta/models/#{model}:generateContent"
        )

        # Step 3: Attach API key as query parameter
        endpoint.query = URI.encode_www_form(key: Rails.application.credentials.google_gimini_api_key)

        # Step 4: Prepare the prompt for the AI
        # - Instructs the model to generate a single, concise paragraph description
        prompt = <<~PROMPT.strip
            - Provide a single 6-digit NAICS code, excluding AI generated verbiage and punctuations, that best applies to the company name #{company_name} the maker of #{brick_title}
            - Provide the website address, excluding AI generated verbiage and punctuations, for the company name #{company_name} the maker of #{brick_title}
            - Provide the 4-digit year of establishment, excluding AI generated verbiage and punctuations, for the company name #{company_name} the maker of #{brick_title}
            - Provide the publicly available company logo for the company name #{company_name} the maker of #{brick_title}
            - Answer Yes or No, excluding AI generated verbiage and punctuations, to whether the following company is black owned #{company_name} the maker of #{brick_title}
            - Answer Yes or No, excluding AI generated verbiage and punctuations, to whether the following company is woman owned #{company_name} the maker of #{brick_title}

            Return structured company data as valid JSON data. Only return real, and accessible URLs.
            Your answer will be evaluated for accuracy, relevance and completeness.

            Company Name: #{company_name}
            #{brick_title} manufacturer

            Required JSON format: 

            {
              "naics": "6-digit NAICS code as string",
              "website": "string",
              "year_established": "4 digit string",
              "logo_url": "string",
              "black_owned": "Yes or No",
              "woman_owned": "Yes or No"
            }

            Rules:
            - No commentary
            - No markdown
            - Valid JSON only
            - Be accurate, relevant and complete
        PROMPT

        # Step 5: Build the request payload in JSON format
        payload = {
          generationConfig: {
            temperature: 0.0
          },
          contents: [
            {
              parts: [{ text: prompt }]
            }
          ]
        }

        # Step 6: Set up HTTPS connection
        http = Net::HTTP.new(endpoint.host, endpoint.port)
        http.use_ssl = true

        # Step 7: Build POST request with proper headers and JSON body
        request = Net::HTTP::Post.new(endpoint.request_uri)
        request['Content-Type'] = 'application/json'
        request.body = JSON.generate(payload)

        # Step 8: Send the request to the Google Gemini API
        response = http.request(request)

        # Step 9: Parse the JSON response
        body = JSON.parse(response.body)

        text = body.dig("candidates", 0, "content", "parts", 0, "text")

        JSON.parse(text || "{}")
        
      # Step 11: Handle JSON parsing errors or HTTP errors gracefully
      rescue JSON::ParserError, Net::HTTPError => e
        p "[Gemini] #{e.message}"
        'No data generated.'
      end

    end
  end
end


# Domains::Companies::Company.where(id:[1359, 1820, 1821, 1049, 1815, 1814, 1403, 1400, 1395, 1392])
# .update_all(industry_category_type_id: nil)

# cm=Domains::Companies::Company.includes(:cit_records).where(id:[1359, 1820, 1821, 1049, 1815, 1814, 1403, 1400, 1395, 1392])
# cm.each do |c|
#   c.cit_records.each do |cr|
#     cr.update(capture_status: 0)
#   end
# end
