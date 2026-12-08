# frozen_string_literal: true
class SearchBuilder < Blacklight::SearchBuilder
  include Blacklight::Solr::SearchBuilderBehavior
  include BlacklightRangeLimit::RangeLimitBuilder


  MAX_QUERY_WORDS = 64
  DEFAULT_MM = '3<-1 5<-2 6<90%'
  FIELD_PREFIX_REGEX = /\b(?:ti|au|su):(?=\S)/i
  FIELD_PREFIX_ALIASES = {
    :'f.ti.qf' => 'full_title_tsim^3 title_tsim^2 title_addl_tsim',
    :'f.au.qf' => 'author_tsim',
    :'f.su.qf' => 'subject_tsim'
  }.freeze
  PIPE_OPERAND_REGEX = /(?:[+-])?(?:[A-Za-z_][A-Za-z0-9_]*:)?(?:"[^"]*"|[^\s()|]+)/
  PIPE_CHAIN_REGEX = /#{PIPE_OPERAND_REGEX}(?:\s*\|\s*#{PIPE_OPERAND_REGEX})+/

  self.default_processor_chain += [
    :add_inclusive_facet_fq_to_solr,
    :tag_and_exclude_facets,
    :filter_individual_issues,
    :normalize_boolean_query_operators,
    :boost_and_expand_id_queries,
    :apply_fulltext_join,
    :request_fulltext_indicator
  ]

  def id_fetch_query?(solr_parameters)
    raw_param_q = blacklight_params[:q] || blacklight_params['q']
    return true if raw_param_q.is_a?(Hash) || (defined?(ActionController::Parameters) && raw_param_q.is_a?(ActionController::Parameters))

    solr_q = (solr_parameters[:q] || solr_parameters['q']).to_s
    solr_q.start_with?('{!lucene}id:', '{!terms f=id}')
  end

  def normalize_boolean_query_operators(solr_parameters)
    return unless solr_parameters
    return if id_fetch_query?(solr_parameters)

    q = (solr_parameters[:q] || blacklight_params[:q] || blacklight_params['q'])&.to_s
    return if q.blank?

    # Enforce exact phrase matching (qs=0) for user-quoted phrases across all search fields
    # while preserving explicit proximity syntax (e.g. "Barbara Howard"~2) and ps phrase boosts.
    solr_parameters[:qs] = 0
    # Require all terms for 1-, 2-, and 3-word queries so 3-word searches (e.g. "Indian Act Regulation*")
    # cannot silently drop a term and return false positives.
    solr_parameters[:mm] ||= DEFAULT_MM

    # Prevent Lucene TooManyNestedClauses (maxClauseCount=1024 across ~32 qf fields)
    # when patrons paste very long titles/abstracts into the search box.
    words = q.strip.split(/\s+/)
    if words.length > MAX_QUERY_WORDS
      q = words.first(MAX_QUERY_WORDS).join(' ')
      q = "#{q}\"" if q.count('"').odd?
      solr_parameters[:q] = q
    end

    # If the user used the documented '|' alternate term operator, group adjacent
    # alternatives into parenthesized OR clauses (e.g. "ontario york | toronto" ->
    # "ontario (york OR toronto)") so surrounding terms remain required.
    if q.include?('|')
      q = group_pipe_alternates(q)
      solr_parameters[:q] = q
    end

    # Support documented field search prefixes (ti:, au:, su:) via Solr edismax aliases.
    if q.match?(FIELD_PREFIX_REGEX)
      FIELD_PREFIX_ALIASES.each { |k, v| solr_parameters[k] ||= v }
    end

    # Track the normalized/capped user query for apply_fulltext_join before
    # boost_and_expand_id_queries wraps single-token IDs into `(tok) OR id:...`.
    @normalized_user_q = q.strip

    # Only relax minimum match to 1 when there is an unparenthesized top-level OR
    # (so grouped queries like "ontario (york OR toronto)" still require "ontario").
    if has_top_level_or?(q)
      solr_parameters[:mm] = 1
    end
  end

  def group_pipe_alternates(query)
    query.gsub(PIPE_CHAIN_REGEX) do |chain|
      parts = chain.split(/\s*\|\s*/).reject(&:empty?)
      "(#{parts.join(' OR ')})"
    end
  end

  def has_top_level_or?(query)
    stripped = query.gsub(/"[^"]*"/, ' ')
    loop do
      collapsed = stripped.gsub(/\([^()]*\)/, ' ')
      break if collapsed == stripped
      stripped = collapsed
    end
    stripped.match?(/\bOR\b/)
  end

  def add_inclusive_facet_fq_to_solr(solr_parameters)
    return unless solr_parameters

    inclusive_params = blacklight_params[:f_inclusive] || blacklight_params['f_inclusive']
    return unless inclusive_params.is_a?(Hash) || inclusive_params.respond_to?(:to_unsafe_h)

    inclusive_hash = inclusive_params.respond_to?(:to_unsafe_h) ? inclusive_params.to_unsafe_h : inclusive_params
    facet_configs = blacklight_config.facet_fields

    inclusive_hash.each do |field_key, values|
      clean_values = Array(values).compact_blank
      next if clean_values.empty?

      config = facet_configs[field_key] || facet_configs[field_key.to_s] || facet_configs[field_key.to_sym]
      tag = "tag_#{field_key.to_s.parameterize.underscore}"

      if config&.query.is_a?(Hash)
        clauses = clean_values.map do |val|
          q_conf = config.query[val] || config.query[val.to_s] || config.query[val.to_sym]
          q_conf ? "(#{q_conf[:fq]})" : nil
        end.compact
        if clauses.present?
          fq_str = "{!tag=#{tag}}(#{clauses.join(' OR ')})"
          solr_parameters[:fq] ||= []
          solr_parameters[:fq] << fq_str unless solr_parameters[:fq].include?(fq_str)
        end
        next
      end

      solr_field = (config&.field || field_key).to_s

      # Build OR filter query for multiple values of the same facet
      clause = clean_values.map do |val|
        escaped_val = val.to_s.gsub('\\', '\\\\').gsub('"', '\\"')
        "#{solr_field}:\"#{escaped_val}\""
      end.join(' OR ')

      fq_str = "{!tag=#{tag}}(#{clause})"

      solr_parameters[:fq] ||= []
      solr_parameters[:fq] << fq_str unless solr_parameters[:fq].include?(fq_str)
    end
  end

  def filter_individual_issues(solr_parameters)
    return unless solr_parameters
    return if id_fetch_query?(solr_parameters)

    val = blacklight_params[:include_issues] || blacklight_params['include_issues']
    if val.nil? && scope.respond_to?(:params)
      val = scope.params[:include_issues] || scope.params['include_issues']
    end

    # By default (checked), include issues. Filter out individual issues when unchecked (include_issues=0).
    if val == '0' || val == 'false' || val == false
      solr_parameters[:fq] ||= []
      solr_parameters[:fq] = Array(solr_parameters[:fq])
      solr_parameters[:fq] << '-is_issue:Yes' unless solr_parameters[:fq].include?('-is_issue:Yes')
    end
  end

  def tag_and_exclude_facets(solr_parameters)
    return unless solr_parameters

    # Map each facet field key and Solr field to a unique tag name
    facet_configs = blacklight_config.facet_fields
    tag_map = {}
    facet_configs.each do |key, config|
      solr_field = (config&.field || key).to_s
      tag = "tag_#{key.to_s.parameterize.underscore}"
      tag_map[key.to_s] = tag
      tag_map[solr_field] = tag
      if config&.query.is_a?(Hash)
        config.query.each do |_qkey, qconf|
          tag_map[qconf[:fq]] = tag if qconf[:fq]
        end
      end
    end

    # 1. Normalize and Tag all filter queries in :fq (remove string 'fq' to prevent duplicate params)
    combined_fqs = Array(solr_parameters.delete('fq')) + Array(solr_parameters[:fq])
    if combined_fqs.present?
      solr_parameters[:fq] = combined_fqs.map do |fq_entry|
        next fq_entry unless fq_entry.is_a?(String)

        # Match which facet field this filter belongs to
        matched_tag = nil
        tag_map.each do |field_name, tag|
          if fq_entry == field_name || fq_entry =~ /(?:f=#{Regexp.escape(field_name)}\b|\b#{Regexp.escape(field_name)}\s*:)/
            matched_tag = tag
            break
          end
        end

        if matched_tag && !fq_entry.include?("tag=#{matched_tag}")
          if fq_entry.start_with?('{!')
            fq_entry.sub(/\A\{!/, "{!tag=#{matched_tag} ")
          else
            "{!tag=#{matched_tag}}#{fq_entry}"
          end
        else
          fq_entry
        end
      end.uniq
    end

    # 2. Normalize and Exclude corresponding tags in :'facet.field' (remove string keys to prevent duplicate Solr params)
    raw_facet_fields = Array(solr_parameters.delete('facet.field')) +
                       Array(solr_parameters.delete(:facet_field)) +
                       Array(solr_parameters.delete('facet_field')) +
                       Array(solr_parameters[:'facet.field'])

    if raw_facet_fields.present?
      solr_parameters[:'facet.field'] = raw_facet_fields.map do |field_entry|
        next field_entry unless field_entry.is_a?(String)

        clean_field = field_entry.sub(/\A\{![^}]*\}\s*/, '')
        tag = tag_map[clean_field]

        if tag && !field_entry.include?("ex=#{tag}")
          "{!ex=#{tag} key=#{clean_field}}#{clean_field}"
        else
          field_entry
        end
      end.uniq
    end

    # 3. Normalize and Exclude corresponding tags in :'facet.query'
    raw_facet_queries = Array(solr_parameters.delete('facet.query')) +
                        Array(solr_parameters.delete(:facet_query)) +
                        Array(solr_parameters.delete('facet_query')) +
                        Array(solr_parameters[:'facet.query'])

    if raw_facet_queries.present?
      solr_parameters[:'facet.query'] = raw_facet_queries.map do |query_entry|
        next query_entry unless query_entry.is_a?(String)

        # Ensure local params have key='...' matching query for proper Blacklight facet parsing
        if query_entry =~ /\A\{!ex=([^}]+)\}(.+)\z/
          tag_name = $1
          orig_query = $2
          "{!ex=#{tag_name} key='#{orig_query}'}#{orig_query}"
        else
          query_entry
        end
      end.uniq
    end
  end

  def boost_and_expand_id_queries(solr_parameters)
    return unless solr_parameters
    return if id_fetch_query?(solr_parameters)

    search_field = (blacklight_params[:search_field] || blacklight_params['search_field'])&.to_s
    return if search_field.present? && search_field != 'all_fields'

    raw_q = (blacklight_params[:q] || blacklight_params['q'])&.to_s&.strip
    return if raw_q.blank?

    solr_parameters[:bq] ||= []
    solr_parameters[:bq] = Array(solr_parameters[:bq])

    # Single-token query without special Solr query syntax
    if raw_q =~ /\A[a-zA-Z0-9_\-\.]+\z/
      candidates = generate_id_candidates(raw_q)
      candidates.each do |cid|
        escaped_id = RSolr.solr_escape(cid)
        clause = "id:\"#{escaped_id}\"^50000"
        solr_parameters[:bq] << clause unless solr_parameters[:bq].include?(clause)
      end

      # Unless the user already prefixed with oocihm., expand solr_parameters[:q] so
      # bare identifiers (e.g. N_00005, 72118, 117878, h2971) match the record's ID
      unless raw_q.downcase.start_with?('oocihm.')
        id_clauses = candidates.map { |cid| "id:\"#{RSolr.solr_escape(cid)}\"" }.uniq
        solr_parameters[:q] = "(#{raw_q}) OR #{id_clauses.join(' OR ')}"
        solr_parameters[:mm] = 1
      end
    else
      # Multi-word query (e.g. "MIKAN 117878", "reel H2971", "CIHM 72118")
      # Only expand tokens that actually contain digits (real ID/reel/mikan candidates)
      # so long prose titles don't generate hundreds of useless `id:"oocihm.word"^50000` bq clauses.
      tokens = raw_q.scan(/[a-zA-Z0-9_\-\.]+/).select { |t| t.length >= 3 && t.length <= 50 && t.match?(/\d/) }.uniq.first(5)
      tokens.each do |tok|
        candidates = generate_id_candidates(tok)
        candidates.each do |cid|
          escaped_id = RSolr.solr_escape(cid)
          clause = "id:\"#{escaped_id}\"^50000"
          solr_parameters[:bq] << clause unless solr_parameters[:bq].include?(clause)
        end
      end
    end
  end

  def generate_id_candidates(term)
    candidates = [
      term,
      term.downcase,
      term.upcase
    ]

    if term.downcase.start_with?('oocihm.')
      base = term.sub(/\Aoocihm\./i, '')
      candidates << base
      candidates << base.downcase
      candidates << base.upcase
      if base =~ /\Alac_mikan_(.+)\z/i
        candidates << $1
      elsif base =~ /\Alac_reel_(.+)\z/i
        candidates << $1
        candidates << $1.downcase
      end
    else
      candidates << "oocihm.#{term}"
      candidates << "oocihm.#{term.downcase}"
      candidates << "oocihm.#{term.upcase}"
      candidates << "oocihm.lac_mikan_#{term}"
      candidates << "oocihm.lac_reel_#{term}"
      candidates << "oocihm.lac_reel_#{term.downcase}"
      candidates << "oocihm.lac_reel_#{term.upcase}"

      if term =~ /\A(?:lac_)?reel_(.+)\z/i
        reel_num = $1
        candidates << "oocihm.lac_reel_#{reel_num}"
        candidates << "oocihm.lac_reel_#{reel_num.downcase}"
      elsif term =~ /\A(?:lac_)?mikan_(.+)\z/i
        mikan_num = $1
        candidates << "oocihm.lac_mikan_#{mikan_num}"
      end
    end

    candidates.uniq
  end

  def request_fulltext_indicator(solr_parameters)
    return unless solr_parameters

    # Internal Blacklight ID fetches (e.g. citation, librarian_view, bookmarks)
    # require full document fields including marc_ss for MARC citation exporters.
    if id_fetch_query?(solr_parameters)
      solr_parameters[:fl] = '*'
      solr_parameters[:facet] = false
      solr_parameters[:stats] = false
      return
    end

    raw_fl = solr_parameters[:fl] || solr_parameters['fl'] || '*'
    fl_list = raw_fl.is_a?(Array) ? raw_fl.dup : raw_fl.to_s.split(',').map(&:strip)
    pseudo = 'has_ocr:field(has_full_text_eff)'

    fl_list << pseudo unless fl_list.include?(pseudo)
    solr_parameters[:fl] = fl_list.join(',')
  end


  def apply_fulltext_join(solr_parameters)
    return unless solr_parameters
    return if id_fetch_query?(solr_parameters)

    search_field = (blacklight_params[:search_field] || blacklight_params['search_field'])&.to_s
    raw_q = (solr_parameters[:q] || blacklight_params[:q] || blacklight_params['q'])&.to_s&.strip
    return if raw_q.blank?

    # Cross-core join score computation (score=max) is only needed when sorting
    # by relevance. For date/field sorts, score=none avoids computing and merging
    # relevance scores across millions of OCR pages whose scores are discarded.
    active_sort = (solr_parameters[:sort] || solr_parameters['sort']).to_s
    join_score = (active_sort.blank? || active_sort.include?('score')) ? 'max' : 'none'

    if search_field == 'tx_gen'
      solr_parameters[:defType] = 'lucene'
      if raw_q == '*:*' || raw_q == '*'
        solr_parameters[:q] = '{!frange l=1}has_full_text_eff'
      else
        solr_parameters[:search_mm] = (solr_parameters[:mm] || DEFAULT_MM).to_s
        solr_parameters[:fulltext_q] = raw_q
        solr_parameters[:q_fulltext] = '{!edismax qf="ocrtext ocrtext_general ocrtext_en ocrtext_fr" qs=0 mm=$search_mm v=$fulltext_q}'
        solr_parameters[:q] = %(_query_:"{!join from=manifestid to=manifestid_s fromIndex=content_search score=#{join_score} v=$q_fulltext}" OR _query_:"{!join from=serial_key_s to=id v='{!join from=manifestid to=manifestid_s fromIndex=content_search score=#{join_score} v=$q_fulltext}'}")
      end
    elsif search_field.blank? || search_field == 'all_fields'
      return if raw_q == '*:*' || raw_q == '*'

      # Field-prefixed queries (ti:, au:, su:) target MARC metadata fields only;
      # joining content_search OCR would pollute results with literal "ti"/"au"/"su" tokens.
      return if raw_q.match?(FIELD_PREFIX_REGEX)

      meta_q = (solr_parameters[:q] || raw_q).to_s.strip
      solr_parameters[:defType] = 'lucene'
      solr_parameters[:search_mm] = (solr_parameters[:mm] || DEFAULT_MM).to_s
      solr_parameters[:q_meta] = meta_q
      solr_parameters[:fulltext_q] = (@normalized_user_q.presence || raw_q).to_s.strip
      solr_parameters[:all_fields_qf] ||= (solr_parameters[:qf] || CatalogController::ALL_FIELDS_QF)
      solr_parameters[:all_fields_pf] ||= (solr_parameters[:pf] || CatalogController::ALL_FIELDS_PF)
      solr_parameters[:q_fulltext] = '{!edismax qf="ocrtext ocrtext_general ocrtext_en ocrtext_fr" qs=0 mm=$search_mm v=$fulltext_q}'
      solr_parameters[:q] = %(_query_:"{!edismax qf=$all_fields_qf pf=$all_fields_pf qs=0 mm=$search_mm v=$q_meta}"^2 OR _query_:"{!join from=manifestid to=manifestid_s fromIndex=content_search score=#{join_score} v=$q_fulltext}" OR _query_:"{!join from=serial_key_s to=id v='{!join from=manifestid to=manifestid_s fromIndex=content_search score=#{join_score} v=$q_fulltext}'}")
    end
  end

end
