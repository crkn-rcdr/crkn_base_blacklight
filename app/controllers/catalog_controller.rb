# frozen_string_literal: true
require 'json'
require 'net/http'
require 'stringio'
require 'uri'

# Blacklight controller that handles searches and document requests
class CatalogController < ApplicationController
  include Blacklight::Catalog
  include BlacklightRangeLimit::ControllerOverride
  include Blacklight::Marc::Catalog

  IIIF_CONTENT_SEARCH_TIMEOUT = 20
  IIIF_CONTENT_SEARCH_MAX_PAGES = 20
  IIIF_CONTENT_SEARCH_MAX_SNIPPETS = 5_000
  TX_GEN_SEPARATOR = '-' * 40
  # Keep these query-field weights aligned with the text-aware Solr handlers.
  TEXT_SEARCH_QF_FIELDS = %w[
    all_text_timv
    tx_gen^2
    tx_hant
    tx_cjk
    tx_ja
    tx_ko
    tx_th
    tx_indic
    tx_cyrl
    tx_he
    tx_el
    tx_fr
    tx_de
    tx_nl
    tx_da
    tx_fi
    tx_sv
    tx_es
    tx_it
    tx_hu
    tx_ga
    tx_general_lang
    tx_indigenous
  ].freeze
  # Phrase boost fields (pf): Focus phrase matching on the unified OCR text field
  # (all_text_timv) plus primary language fields rather than evaluating positional
  # phrase slop across 23 separate language fields on every multi-word query.
  TEXT_SEARCH_PF_FIELDS = %w[
    all_text_timv^10
    tx_gen^8
    tx_fr^8
  ].freeze
  ALL_FIELDS_QF = (
    %w[
      id^5000
      id_t^2500
      title_tsim^3
      title_addl_tsim^2
      author_tsim^2
      subject_tsim^2
      archival_ref_ssm^2
      summary_tsim
      finding_aid_ssm
    ] + TEXT_SEARCH_QF_FIELDS
  ).join(' ').freeze
  ALL_FIELDS_PF = TEXT_SEARCH_PF_FIELDS.join(' ').freeze
  TEXT_FIELDS_QF = TEXT_SEARCH_QF_FIELDS.join(' ').freeze
  TEXT_FIELDS_PF = TEXT_SEARCH_PF_FIELDS.join(' ').freeze

  INDEX_VIEW_FL = %w[
    id
    ark
    full_title_tsim
    title_tsim
    title_ssm
    title_addl_tsim
    author_tsim
    author_ssm
    published_ssm
    dates_or_sequential_tsim
    theme_ssim
    subject_ssim
    language_ssim
    depositor_tsim
    format
    notes_tsim
    original_version_note_tsim
    access_note_tsim
    date_added
    is_issue
    is_serial
    parent_id
    issue_count
    has_full_text_eff
    score
  ].join(',').freeze

  # Keep default CSRF verification enabled for all actions.
  before_action :ensure_default_catalog_query, only: :index

  configure_blacklight do |config|
    config.search_builder_class = SearchBuilder

    # Use the standard select handler via POST so long pasted titles/queries
    # never trigger RSolr::Error::Http 414 Request-URI Too Long.
    config.solr_path = 'select'
    config.http_method = :post

    # Performance optimization: Trim fields requested on search result lists (index views)
    # to avoid loading and serializing megabytes of unneeded raw MARC / OCR text blobs.
    config.default_solr_params = {
      fl: INDEX_VIEW_FL
    }
    config.default_document_solr_params = {
      fl: '*'
    }

    # per-page options
    config.per_page = [10, 20, 50, 100]

    # result list title
    config.index.title_field = 'full_title_tsim'

    # result list tools
    config.add_results_document_tool(:bookmark, component: Blacklight::Document::BookmarkComponent, if: :render_bookmarks_control?)
    config.add_results_collection_tool(:sort_widget)
    config.add_results_collection_tool(:per_page_widget)
    config.add_results_collection_tool(:view_type_group)
    config.add_show_tools_partial(:citation)

    # ----- FACETS -----
    config.add_facet_field 'depositor_tsim_str',
                           label: ->(_c) { I18n.t('blacklight.metadata.depositor.label') },
                           component: CheckboxFacetComponent,
                           tag: 'tag_depositor_tsim_str',
                           ex: 'tag_depositor_tsim_str',
                           sort: 'count', limit: 8, suggest: true, index_range: true
                           
    # Publication year (range)
    config.add_facet_field 'pub_date_ssim',
                           label: ->(context) {
                             if CatalogController.heritage?(context)
                               I18n.t('blacklight.metadata.date_range_heritage.label', default: 'Date of Creation')
                             else
                               I18n.t('blacklight.metadata.date_range.label', default: 'Publication Date')
                             end
                           },
                           range: {
                             num_segments: 10,
                             segments: true,
                             maxlength: 4,
                             assumed_boundaries: [1400, Time.now.year + 2],
                             min_value: 1400,
                             chart_js: false
                           }

    # Standard facets (using *_str copies for docValues-backed facets)
    config.add_facet_field 'language_ssim_str',
                           label: ->(_c) { I18n.t('blacklight.metadata.material_language.label') },
                           component: CheckboxFacetComponent,
                           tag: 'tag_language_ssim_str',
                           ex: 'tag_language_ssim_str',
                           sort: 'index', limit: 8, suggest: true, index_range: true

    config.add_facet_field 'rights_statement_ssim_str',
                           label: ->(_c) { I18n.t('blacklight.metadata.right_statements.label') },
                           helper_method: :render_rights_statement_facet_label,
                           component: CheckboxFacetComponent,
                           tag: 'tag_rights_statement_ssim_str',
                           ex: 'tag_rights_statement_ssim_str',
                           sort: 'count', limit: 8, suggest: true, index_range: true
    config.add_facet_field 'theme_ssim_str',
                           label: ->(_c) { I18n.t('blacklight.metadata.theme.label', default: 'Themes') },
                           component: CheckboxFacetComponent,
                           tag: 'tag_theme_ssim_str',
                           ex: 'tag_theme_ssim_str',
                           if: ->(context, _config, _facet = nil) { CatalogController.heritage?(context) },
                           sort: 'count', limit: 8, suggest: true, index_range: true
    config.add_facet_field 'subject_ssim_str',
                           label: ->(_c) { I18n.t('blacklight.metadata.subject.label') },
                           component: CheckboxFacetComponent,
                           tag: 'tag_subject_ssim_str',
                           ex: 'tag_subject_ssim_str',
                           sort: 'count', limit: 8, suggest: true, index_range: true
    config.add_facet_field 'author_ssm_str',
                           label: ->(_c) { I18n.t('blacklight.metadata.creator.label') },
                           component: CheckboxFacetComponent,
                           tag: 'tag_author_ssm_str',
                           ex: 'tag_author_ssm_str',
                           sort: 'count', limit: 8, suggest: true, index_range: true

    # Materials facet (English values from 999$e)
    #config.add_facet_field 'materials_ssim_en',
    #                       label: 'Materials',
    #                       sort: 'count', limit: 8, suggest: true, index_range: true

    # Hierarchical Collections facet (uses slash-delimited paths in collectionen_path / collectionfr_path)
    config.add_facet_field 'collectionen_path',
      label:  ->(_c) { I18n.t('blacklight.metadata.collection.label') },
      component: Blacklight::Hierarchy::FacetFieldListComponent,
      tag: 'tag_collectionen_path',
      ex: 'tag_collectionen_path',
      if: ->(context, _config, _facet = nil) { CatalogController.language_code_for(context) != 'fr' }
    config.add_facet_field 'collectionfr_path',
      label:  ->(_c) { I18n.t('blacklight.metadata.collection.label') },
      component: Blacklight::Hierarchy::FacetFieldListComponent,
      tag: 'tag_collectionfr_path',
      ex: 'tag_collectionfr_path',
      if: ->(context, _config, _facet = nil) { CatalogController.language_code_for(context) == 'fr' }
    # Tell blacklight-hierarchy how to parse the field into a tree (use slash delimiter)
    # key is the field name prefix before the last underscore
    config.facet_display = {
      hierarchy: {
        'collectionen' => [['path'], '/'],
        'collectionfr' => [['path'], '/']
      }
    }
    
    config.add_facet_field 'resource_type_ssim_str',
                           label: ->(_c) { I18n.t('blacklight.metadata.resource_type.label') },
                           helper_method: :format_resource_type_label,
                           component: CheckboxFacetComponent,
                           tag: 'tag_resource_type_ssim_str',
                           ex: 'tag_resource_type_ssim_str',
                           # Heritage only: hidden in Canadiana because Collection already covers it (platform-development#118).
                           # resource_type_ssim is still indexed, so f[resource_type_ssim_str][] API filters keep working.
                           if: ->(context, _config, _facet = nil) { CatalogController.heritage?(context) },
                           sort: 'count', limit: 8, suggest: true, index_range: true
                           
    config.add_facet_field 'serial_title_str',
                           label: ->(_c) { I18n.t('blacklight.metadata.serial_title.label') },
                           component: CheckboxFacetComponent,
                           tag: 'tag_serial_title_str',
                           ex: 'tag_serial_title_str',
                           if: ->(context, _config, _facet = nil) { !CatalogController.heritage?(context) },
                           sort: 'count', limit: 8, suggest: true, index_range: true


    config.add_facet_field 'has_full_text',
                           label: ->(_c) { I18n.t('blacklight.metadata.has_full_text.label', default: 'Full Text Search') },
                           component: CheckboxFacetComponent,
                           helper_method: :render_full_text_facet_label,
                           tag: 'tag_has_full_text',
                           ex: 'tag_has_full_text',
                           query: {
                             available: {
                               label: 'Available',
                               fq: '{!frange l=1}has_full_text_eff'
                             },
                             not_available: {
                               label: 'Not Available',
                               fq: '{!frange u=0}has_full_text_eff'
                             }
                           }

    # Send facet field list to Solr
    config.add_facet_fields_to_solr_request!

    # ----- INDEX (search results / stub records) FIELDS -----
    # Staff decisions on stub records:
    # Canadiana: format, creator, published, subject, language, source institution, identifier
    # Heritage: format, creator, dates/volumes, themes, source institution, identifier, notes
    config.add_index_field 'format', label: 'Format', helper_method: :format_icon
    config.add_index_field 'author_ssm',
                           label: ->(_f, _c) { I18n.t('blacklight.metadata.creator.label') },
                           helper_method: :format_facet
    config.add_index_field 'published_ssm',
                           label: ->(_f, _c) { I18n.t('blacklight.metadata.published.label') }
    config.add_index_field 'dates_or_sequential_tsim',
                           label: ->(_f, _c) { I18n.t('blacklight.metadata.dates_or_sequential.label') },
                           helper_method: :format_text,
                           if: ->(context, _config, _doc = nil) { CatalogController.heritage?(context) }
    config.add_index_field 'theme_ssim',
                           label: ->(_f, _c) { I18n.t('blacklight.metadata.theme.label', default: 'Themes') },
                           helper_method: :format_facet,
                           if: ->(context, _config, _doc = nil) { CatalogController.heritage?(context) }
    config.add_index_field 'subject_ssim',
                           label: ->(_f, _c) { I18n.t('blacklight.metadata.subject.label') },
                           helper_method: :format_facet,
                           if: ->(context, _config, _doc = nil) { !CatalogController.heritage?(context) }
    config.add_index_field 'language_ssim',
                           label: ->(_f, _c) { I18n.t('blacklight.metadata.language.label') },
                           helper_method: :format_facet,
                           if: ->(context, _config, _doc = nil) { !CatalogController.heritage?(context) }
    config.add_index_field 'depositor_tsim',
                           label: ->(_f, _c) { I18n.t('blacklight.metadata.depositor.label') },
                           helper_method: :format_facet
    config.add_index_field 'id',
                           label: ->(_f, _c) { I18n.t('blacklight.metadata.id.label') },
                           helper_method: :format_identifier
    config.add_index_field 'notes_tsim',
                           label: ->(_f, _c) { I18n.t('blacklight.metadata.notes.label') },
                           helper_method: :format_text,
                           if: ->(context, _config, _doc = nil) { CatalogController.heritage?(context) }

    # ----- SHOW FIELDS -----
    #config.add_show_field 'title_ssm',  label: ->(_f, _c) { I18n.t('blacklight.metadata.title.label') }, helper_method: :format_text
    #config.add_show_field 'subtitle_tsim', label: ->(_f, _c) { I18n.t('blacklight.metadata.subtitle.label') }, helper_method: :format_text
    #config.add_show_field 'title_addl_tsim', label: ->(_f, _c) { I18n.t('blacklight.metadata.other_titles.label') }, helper_method: :format_text
    config.add_show_field 'rights_stat_tsim',
                          label: ->(_f, _c) { I18n.t('blacklight.metadata.right_statements.label') },
                          helper_method: :format_rights_statement_text,
                          if: ->(context, field_config, document) { context.helpers.rights_statement_present?(field_config, document) }
    config.add_show_field 'ark', label: ->(_f, _c) { I18n.t('blacklight.metadata.persistent_url.label') }, helper_method: :value_link
    config.add_show_field 'language_ssim', label: ->(_f, _c) { I18n.t('blacklight.metadata.language.label') }, helper_method: :format_facet
    config.add_show_field 'author_ssm', label: ->(_f, _c) { I18n.t('blacklight.metadata.creator.label') }, helper_method: :format_facet
    config.add_show_field 'archival_ref_ssm', label: ->(_f, _c) { I18n.t('blacklight.metadata.archival_ref.label', default: 'Archival Reference') }, helper_method: :format_text
    config.add_show_field 'theme_ssim', label: ->(_f, _c) { I18n.t('blacklight.metadata.theme.label', default: 'Themes') }, helper_method: :format_facet
    config.add_show_field 'varying_title_tsim', label: ->(_f, _c) { I18n.t('blacklight.metadata.varying_title.label', default: 'Varying Form of Title') }, helper_method: :format_text
    config.add_show_field 'title_added_entry_tsim', label: ->(_f, _c) { I18n.t('blacklight.metadata.title_added_entry.label', default: 'Added Title') }, helper_method: :format_text
    config.add_show_field 'place_added_entry_tsim', label: ->(_f, _c) { I18n.t('blacklight.metadata.place_added_entry.label', default: 'Associated Place') }, helper_method: :format_text
    config.add_show_field 'related_items_tsim', label: ->(_f, _c) { I18n.t('blacklight.metadata.related_items.label', default: 'Related Items') }, helper_method: :format_text
    config.add_show_field 'complex_linking_note_tsim', label: ->(_f, _c) { I18n.t('blacklight.metadata.complex_linking_note.label', default: 'Complex Linking Entry Note') }, helper_method: :format_text
    config.add_show_field 'summary_tsim', label: ->(_f, _c) { I18n.t('blacklight.metadata.summary.label', default: 'Summary') }, helper_method: :format_text
    config.add_show_field 'finding_aid_ssm', label: ->(_f, _c) { I18n.t('blacklight.metadata.finding_aid.label', default: 'Finding Aid') }, helper_method: :format_text
    config.add_show_field 'subject_ssim', label: ->(_f, _c) { I18n.t('blacklight.metadata.subject.label') }, helper_method: :format_facet
    config.add_show_field 'depositor_tsim', label: ->(_f, _c) { I18n.t('blacklight.metadata.depositor.label') }, helper_method: :format_facet
    config.add_show_field 'published_ssm', label: ->(_f, _c) { I18n.t('blacklight.metadata.published.label') }
    config.add_show_field 'dates_or_sequential_tsim', label: ->(_f, _c) { I18n.t('blacklight.metadata.dates_or_sequential.label') }, helper_method: :format_text
    config.add_show_field 'id', label: ->(_f, _c) { I18n.t('blacklight.metadata.id.label') }, helper_method: :format_identifier
    #config.add_show_field 'pub_date_ssim', label: ->(_f, _c) { I18n.t('blacklight.metadata.date.label') }
    config.add_show_field 'notes_tsim', label: ->(_f, _c) { I18n.t('blacklight.metadata.notes.label') }, helper_method: :format_text
    config.add_show_field 'original_version_note_tsim', label: ->(_f, _c) { I18n.t('blacklight.metadata.original_version_note.label') }, helper_method: :format_text
    #config.add_show_field 'access_note_tsim', label: ->(_f, _c) { I18n.t('blacklight.metadata.access_note.label') }, helper_method: :format_text
    #config.add_show_field 'source_of_description_tsim', label: ->(_f, _c) { I18n.t('blacklight.metadata.source_of_description.label') }, helper_method: :format_text
    config.add_show_field 'date_added', label: ->(_f, _c) { I18n.t('blacklight.metadata.date_added.label') }, helper_method: :format_date

    # ----- SEARCH FIELDS -----
    config.add_search_field('all_fields') do |field|
      field.solr_parameters = { qf: ALL_FIELDS_QF, pf: ALL_FIELDS_PF }
      field.label = ->(_c) { I18n.t('blacklight.metadata.all_fields.label') }
    end

    config.add_search_field('full_title_tsim') do |field|
      field.solr_parameters = { qf: 'full_title_tsim', pf: 'full_title_tsim' }
      field.label = ->(_c) { I18n.t('blacklight.metadata.title.label') }
    end

    config.add_search_field('author_tsim') do |field|
      field.solr_parameters = { qf: 'author_tsim', pf: 'author_tsim' }
      field.label = ->(_c) { I18n.t('blacklight.metadata.creator.label') }
    end

    config.add_search_field('subject_tsim') do |field|
      field.qt = 'search'
      field.solr_parameters = { qf: 'subject_tsim', pf: 'subject_tsim' }
      field.label = ->(_c) { I18n.t('blacklight.metadata.subject.label') }
    end

    config.add_search_field('tx_gen') do |field|
      field.solr_parameters = { qf: TEXT_FIELDS_QF, pf: TEXT_FIELDS_PF }
      field.label = ->(_c) { I18n.t('blacklight.metadata.fulltx.label') }
    end

    # ----- SORTS -----
    config.add_sort_field 'relevance',        sort: 'score desc', label: ->(_c) { I18n.t('blacklight.sort.relevance.label') }
    config.add_sort_field 'year-desc',        sort: 'pub_date_ssim desc',              label: ->(_c) { I18n.t('blacklight.sort.year_desc.label') }
    config.add_sort_field 'year-asc',         sort: 'pub_date_ssim asc',               label: ->(_c) { I18n.t('blacklight.sort.year_asc.label') }
    config.add_sort_field 'date-added-desc',  sort: 'date_added desc',               label: ->(_c) { I18n.t('blacklight.sort.date_added_desc.label') }
    config.add_sort_field 'date-added-asc',   sort: 'date_added asc',                label: ->(_c) { I18n.t('blacklight.sort.date_added_asc.label') }

    # Autocomplete / suggest
    config.spell_max = 5
    config.autocomplete_enabled = true
    config.autocomplete_path = 'suggest'

    # keep params tidy and preserve custom parameters across search state
    config.filter_search_state_fields = true
    config.search_state_fields.concat([:include_issues, :lang]) if config.respond_to?(:search_state_fields) && config.search_state_fields.is_a?(Array)

    # Disable server-side search session persistence in SQLite to eliminate
    # cross-server ID collisions across load-balanced portal servers.
    config.track_search_session.storage = false
  end

  # Override Blacklight's track action to eliminate reliance on server-side SQLite search_id.
  # Search parameters (q, lang, f, page, sort, etc.) are preserved directly without search_id.
  def track
    doc_params = request.query_parameters.except('id', 'search_id', 'counter', 'commit', 'utf8')
    redirect_to solr_document_path(params[:id], doc_params)
  end

  def tx_gen
    fetch_result = search_service.fetch(params[:id])
    document = fetch_result.is_a?(Array) ? fetch_result.last : fetch_result
    return head :not_found if document.blank?

    ark = Array(document['ark']).map(&:to_s).find(&:present?)
    return head :not_found if ark.blank?

    query = params[:q].to_s.strip
    if query.blank?
      return render plain: 'Parameter q is required for IIIF content search.', status: :bad_request, content_type: 'text/plain; charset=utf-8'
    end
    if wildcard_query?(query)
      return render plain: 'Wildcard queries like :*:* are not supported by IIIF content search. Please provide a keyword, for example q=canada.',
                    status: :bad_request,
                    content_type: 'text/plain; charset=utf-8'
    end

    tx_content = iiif_content_search_text(ark: ark, query: query)
    if tx_content.blank?
      return render plain: "No IIIF content search matches were found for q=#{query.inspect} on this record.",
                    status: :not_found,
                    content_type: 'text/plain; charset=utf-8'
    end

    marc_metadata = extract_marc_metadata(document)
    export_payload = build_tx_export_payload(
      id: params[:id],
      ark: ark,
      query: query,
      marc_metadata: marc_metadata,
      text_matches: tx_content
    )

    safe_id = params[:id].to_s.gsub(/[^0-9A-Za-z.\-_]+/, '_')
    safe_q = query.gsub(/[^0-9A-Za-z.\-_]+/, '_')[0, 48]
    safe_q = 'query' if safe_q.blank?
    send_data export_payload,
              filename: "#{safe_id}_tx_gen_#{safe_q}.txt",
              type: 'text/plain; charset=utf-8',
              disposition: 'attachment'
  rescue Blacklight::Exceptions::RecordNotFound
    head :not_found
  rescue StandardError => e
    Rails.logger.warn("IIIF content search export failed for #{params[:id]}: #{e.class}: #{e.message}") if defined?(Rails)
    head :bad_gateway
  end

  private def iiif_content_search_text(ark:, query:)
    ark_path = normalize_iiif_ark_path(ark)
    return '' if ark_path.blank?

    base = Rails.configuration.x.iiif_content_search_base.to_s.sub(%r{/+\z}, '')
    return '' if base.blank?

    current_url = "#{base}/#{ark_path}?#{URI.encode_www_form(q: query)}"
    visited = {}
    snippets = []
    pages = 0

    while current_url.present? && pages < IIIF_CONTENT_SEARCH_MAX_PAGES
      break if visited[current_url]
      visited[current_url] = true
      pages += 1

      payload = fetch_json(current_url)
      items = Array(payload['items'])
      items.each do |item|
        bodies = item['body'].is_a?(Array) ? item['body'] : [item['body']]
        bodies.each do |body|
          next unless body.is_a?(Hash)
          value = body['value'].to_s.strip
          next if value.blank?
          snippets << value
          break if snippets.length >= IIIF_CONTENT_SEARCH_MAX_SNIPPETS
        end
        break if snippets.length >= IIIF_CONTENT_SEARCH_MAX_SNIPPETS
      end
      break if snippets.length >= IIIF_CONTENT_SEARCH_MAX_SNIPPETS

      next_ref = payload['next']
      current_url =
        if next_ref.is_a?(Hash)
          next_ref['id'].to_s
        else
          next_ref.to_s
        end
      current_url = nil if current_url.blank?
    end

    snippets.uniq.join("\n")
  end

  private def normalize_iiif_ark_path(ark_value)
    ark_path = ark_value.to_s.strip
    ark_path = ark_path.sub(%r{\Ahttps?://n2t\.net/ark:/?}i, '')
    ark_path = ark_path.sub(%r{\Aark:/?}i, '')
    ark_path = ark_path.sub(%r{\A/+}, '')
    ark_path
  end

  private def fetch_json(url)
    uri = URI.parse(url)
    Net::HTTP.start(uri.host, uri.port,
                    use_ssl: uri.scheme == 'https',
                    open_timeout: IIIF_CONTENT_SEARCH_TIMEOUT,
                    read_timeout: IIIF_CONTENT_SEARCH_TIMEOUT) do |http|
      req = Net::HTTP::Get.new(uri.request_uri)
      req['Accept'] = 'application/json'
      res = http.request(req)
      raise "IIIF content search returned #{res.code}" unless res.is_a?(Net::HTTPSuccess)

      JSON.parse(res.body)
    end
  end

  private def extract_marc_metadata(document)
    if document.respond_to?(:to_marc)
      record = document.to_marc
      return format_marc_record_as_text(record) if record.present?
    end

    return '' unless document.respond_to?(:export_as_marcxml)

    marcxml = document.export_as_marcxml.to_s
    return '' if marcxml.blank?

    if defined?(MARC::XMLReader)
      record = MARC::XMLReader.new(StringIO.new(marcxml)).first
      return format_marc_record_as_text(record) if record.present?
    end

    # Final fallback: flatten MARCXML tags while preserving line breaks.
    ActionController::Base.helpers.strip_tags(marcxml.gsub(/>\s*</, ">\n<"))
           .split("\n")
           .map(&:strip)
           .reject(&:blank?)
           .join("\n")
  rescue StandardError => e
    Rails.logger.warn("MARC export failed for #{params[:id]}: #{e.class}: #{e.message}") if defined?(Rails)
    ''
  end

  private def format_marc_record_as_text(record)
    lines = []
    leader = record.respond_to?(:leader) ? record.leader.to_s.strip : ''
    lines << "LDR #{leader}" if leader.present?

    Array(record.fields).each do |field|
      if field.respond_to?(:subfields) && field.subfields.present?
        ind1 = field.respond_to?(:indicator1) ? field.indicator1.to_s : ' '
        ind2 = field.respond_to?(:indicator2) ? field.indicator2.to_s : ' '
        indicators = "#{ind1}#{ind2}".tr(' ', '#')
        subfields = field.subfields.map { |sf| "$#{sf.code} #{sf.value.to_s.strip}" }.reject(&:blank?).join(' ')
        lines << [field.tag.to_s, indicators, subfields].reject(&:blank?).join(' ').strip
      else
        value = field.respond_to?(:value) ? field.value.to_s.strip : field.to_s.strip
        next if value.blank?
        lines << "#{field.tag} #{value}".strip
      end
    end

    lines.reject(&:blank?).join("\n")
  end

  private def build_tx_export_payload(id:, ark:, query:, marc_metadata:, text_matches:)
    sections = []

    sections << [
      'Record',
      TX_GEN_SEPARATOR,
      "ID: #{id}",
      "ARK: #{ark}",
      "Query: #{query}"
    ].join("\n")

    if marc_metadata.present?
      sections << [
        'MARC Metadata',
        TX_GEN_SEPARATOR,
        marc_metadata
      ].join("\n")
    end

    sections << [
      'Text Matches',
      TX_GEN_SEPARATOR,
      text_matches
    ].join("\n")

    sections.join("\n\n")
  end

  private def wildcard_query?(query)
    normalized = query.to_s.strip
    normalized == '*' || normalized == ':*:*'
  end

  private def ensure_default_catalog_query
    return unless controller_name == 'catalog'
    return unless request.get?
    return unless request.format.html?

    query_params = request.query_parameters.deep_dup
    defaults_added = false

    if query_params['search_field'].blank?
      query_params['search_field'] = 'all_fields'
      defaults_added = true
    end

    unless query_params.key?('q')
      query_params['q'] = ''
      defaults_added = true
    end

    if query_params.key?('query_fragment') || query_params.key?('only_values')
      query_params.delete('query_fragment')
      query_params.delete('only_values')
      defaults_added = true
    end

    redirect_to search_catalog_path(query_params) if defaults_added
  end

  def facet
    @facet = blacklight_config.facet_fields[params[:id]]
    raise ActionController::RoutingError, 'Not Found' unless @facet

    @response = if params[:only_values].present? && params[:query_fragment].present?
                  search_service.facet_suggest_response(@facet.key, params[:query_fragment])
                else
                  search_service.facet_field_response(@facet.key)
                end
    @display_facet = @response.aggregations[@facet.field]

    @presenter = @facet.presenter.new(@facet, @display_facet, view_context)
    @pagination = @presenter.paginator
    respond_to do |format|
      format.html do
        return render 'facet_values', layout: false if params[:only_values]
        return render layout: false if request.xhr?
      end
      format.json
    end
  end

  def self.language_code_for(context)
    lang =
      if context.respond_to?(:content_lang) && context.content_lang.present?
        context.content_lang
      elsif context.respond_to?(:params) && context.params[:lang].present?
        context.params[:lang]
      else
        I18n.locale.to_s
      end

    lang.to_s.downcase
  end

  def self.heritage?(context = nil)
    return true if ENV['PORTAL']&.to_s&.downcase == 'heritage'
    return true if ENV['SOLR_URL']&.include?('heritage')
    return true if ENV['BLACKLIGHT_HOST_ADDR']&.include?('heritage')
    return true if Dir.pwd.downcase.include?('heritage')
    if context.respond_to?(:request) && context.request
      return true if context.request.host.to_s.include?('heritage')
    elsif context.respond_to?(:controller) && context.controller&.respond_to?(:request)
      return true if context.controller.request&.host.to_s.include?('heritage')
    end
    false
  end
end








