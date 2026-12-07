# frozen_string_literal: true

require "test_helper"

class DownloadToolbarComponentTest < ViewComponent::TestCase
  def build_doc(id: "oocihm.13566", ark: "https://n2t.net/ark:/69429/m0c824b31w5q")
    SolrDocument.new("id" => id, "ark" => ark)
  end

  test "renders all three download buttons enabled when all URIs are present" do
    data = {
      "docPdfUri" => "https://download.example.test/download/access/69429/m0c824b31w5q.pdf?sig=abc",
      "pagePdfUri" => "https://download.example.test/download/access/69429/c1.pdf?sig=def",
      "pageImgUri" => "https://image.example.test/iiif/2/69429%2Fc1/full/max/0/default.jpg"
    }

    rendered = DownloadsController.stub(:download_data_for, data) do
      render_inline(DownloadToolbarComponent.new(document: build_doc, page_num: 1))
    end

    toolbar = rendered.at_css("#download-toolbar")
    assert_not_nil toolbar
    assert_equal "oocihm.13566", toolbar["data-docid"]
    assert_equal "69429/m0c824b31w5q", toolbar["data-arkpath"]

    img_btn = rendered.at_css("#btn-download-img")
    page_btn = rendered.at_css("#btn-download-page")
    full_btn = rendered.at_css("#btn-download-full")

    assert_equal data["pageImgUri"], img_btn["href"]
    assert_equal data["pagePdfUri"], page_btn["href"]
    assert_equal data["docPdfUri"], full_btn["href"]
    refute_includes img_btn["class"].to_s, "disabled"
    refute_includes page_btn["class"].to_s, "disabled"
    refute_includes full_btn["class"].to_s, "disabled"

    spinner = rendered.at_css("#download-status .spinner-border")
    assert_not_nil spinner["hidden"]
    assert_equal "", rendered.at_css("#download-status .download-status-text").text.strip
  end

  test "renders IMG enabled and PDFs disabled when only image URI is available (e.g. Heritage reel)" do
    data = {
      "docPdfUri" => "",
      "pagePdfUri" => "",
      "pageImgUri" => "https://image.example.test/iiif/2/69429%2Fc1/full/max/0/default.jpg"
    }

    rendered = DownloadsController.stub(:download_data_for, data) do
      render_inline(DownloadToolbarComponent.new(document: build_doc(id: "oocihm.lac_reel_c4516", ark: "ark:/69429/m0reel"), page_num: 3))
    end

    assert_equal "69429/m0reel", rendered.at_css("#download-toolbar")["data-arkpath"]

    img_btn = rendered.at_css("#btn-download-img")
    page_btn = rendered.at_css("#btn-download-page")
    full_btn = rendered.at_css("#btn-download-full")

    assert_equal data["pageImgUri"], img_btn["href"]
    refute_includes img_btn["class"].to_s, "disabled"
    assert_includes page_btn["class"].to_s, "disabled"
    assert_equal "true", page_btn["aria-disabled"]
    assert_includes full_btn["class"].to_s, "disabled"
    assert_equal "true", full_btn["aria-disabled"]
    assert_not_nil rendered.at_css("#download-status .spinner-border")["hidden"]
  end

  test "renders all buttons disabled with checking status on cache miss" do
    data = { "docPdfUri" => "", "pagePdfUri" => "", "pageImgUri" => "", "cacheHit" => false }

    rendered = DownloadsController.stub(:download_data_for, data) do
      render_inline(DownloadToolbarComponent.new(document: build_doc, page_num: 0))
    end

    %w[#btn-download-img #btn-download-page #btn-download-full].each do |selector|
      btn = rendered.at_css(selector)
      assert_includes btn["class"].to_s, "disabled"
      assert_equal "true", btn["aria-disabled"]
    end

    spinner = rendered.at_css("#download-status .spinner-border")
    assert_nil spinner["hidden"]
    assert_equal I18n.t("blacklight.tools.download_checking"), rendered.at_css("#download-status .download-status-text").text.strip
  end

  test "clamps non-positive page_num to 1 and strips ark prefixes" do
    component = DownloadToolbarComponent.new(
      document: build_doc(ark: "https://n2t.net/ark:/69429/m0abc123"),
      page_num: -5
    )
    assert_equal 1, component.page_num
    assert_equal "69429/m0abc123", component.ark_path
  end
end
