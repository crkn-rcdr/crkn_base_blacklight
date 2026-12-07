# frozen_string_literal: true

require "test_helper"

class CatalogControllerFacetConfigTest < ActiveSupport::TestCase
  FakeRequest = Struct.new(:host)
  FakeContext = Struct.new(:request)

  def with_portal_env(portal: nil, solr_url: nil, host_addr: nil, pwd: "/app/canadiana")
    saved = {
      "PORTAL" => ENV["PORTAL"],
      "SOLR_URL" => ENV["SOLR_URL"],
      "BLACKLIGHT_HOST_ADDR" => ENV["BLACKLIGHT_HOST_ADDR"]
    }
    ENV["PORTAL"] = portal
    ENV["SOLR_URL"] = solr_url
    ENV["BLACKLIGHT_HOST_ADDR"] = host_addr
    Dir.stub(:pwd, pwd) { yield }
  ensure
    saved.each { |k, v| v.nil? ? ENV.delete(k) : ENV[k] = v }
  end

  test "heritage? detects Heritage via PORTAL env, SOLR_URL, BLACKLIGHT_HOST_ADDR, pwd, or request host" do
    with_portal_env(portal: "canadiana", solr_url: "http://solr:8983/solr/canadiana") do
      assert_equal false, CatalogController.heritage?(FakeContext.new(FakeRequest.new("www2-beta.canadiana.ca")))
      assert_equal true, CatalogController.heritage?(FakeContext.new(FakeRequest.new("www2-heritage.canadiana.ca")))
    end

    with_portal_env(portal: "heritage") do
      assert_equal true, CatalogController.heritage?(FakeContext.new(FakeRequest.new("localhost")))
    end

    with_portal_env(solr_url: "http://solr:8983/solr/heritage") do
      assert_equal true, CatalogController.heritage?(FakeContext.new(FakeRequest.new("localhost")))
    end

    with_portal_env(pwd: "/srv/crkn_heritage_blacklight") do
      assert_equal true, CatalogController.heritage?(FakeContext.new(FakeRequest.new("localhost")))
    end
  end

  test "resource_type_ssim_str facet is enabled on Heritage and hidden on Canadiana (Issue #118)" do
    facet = CatalogController.blacklight_config.facet_fields["resource_type_ssim_str"]
    assert_not_nil facet, "Expected resource_type_ssim_str facet to be configured"
    assert facet.if.respond_to?(:call), "Expected resource_type_ssim_str to have a conditional :if proc"

    CatalogController.stub(:heritage?, false) do
      assert_equal false, facet.if.call(nil, facet)
    end

    CatalogController.stub(:heritage?, true) do
      assert_equal true, facet.if.call(nil, facet)
    end
  end

  test "theme_ssim_str facet is Heritage-only and serial_title_str is Canadiana-only" do
    theme_facet = CatalogController.blacklight_config.facet_fields["theme_ssim_str"]
    serial_facet = CatalogController.blacklight_config.facet_fields["serial_title_str"]

    assert_not_nil theme_facet
    assert_not_nil serial_facet

    CatalogController.stub(:heritage?, false) do
      assert_equal false, theme_facet.if.call(nil, theme_facet)
      assert_equal true, serial_facet.if.call(nil, serial_facet)
    end

    CatalogController.stub(:heritage?, true) do
      assert_equal true, theme_facet.if.call(nil, theme_facet)
      assert_equal false, serial_facet.if.call(nil, serial_facet)
    end
  end

  test "collectionen_path and collectionfr_path facets toggle by I18n locale" do
    en_facet = CatalogController.blacklight_config.facet_fields["collectionen_path"]
    fr_facet = CatalogController.blacklight_config.facet_fields["collectionfr_path"]

    assert_not_nil en_facet
    assert_not_nil fr_facet

    I18n.with_locale(:en) do
      assert_equal true, en_facet.if.call(nil, en_facet)
      assert_equal false, fr_facet.if.call(nil, fr_facet)
    end

    I18n.with_locale(:fr) do
      assert_equal false, en_facet.if.call(nil, en_facet)
      assert_equal true, fr_facet.if.call(nil, fr_facet)
    end
  end
end
