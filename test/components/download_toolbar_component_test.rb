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

    DownloadsController.stub(:download_data_for, data) do
      render_inline(DownloadToolbarComponent.new(document: build_doc, page_num: 1))
    end

    assert_selector "#download-toolbar[data-docid='oocihm.13566'][data-arkpath='69429/m0c824b31w5q']"
    assert_selector "#btn-download-img:not(.disabled)[href='#{data['pageImgUri']}']"
    assert_selector "#btn-download-page:not(.disabled)[href='#{data['pagePdfUri']}']"
    assert_selector "#btn-download-full:not(.disabled)[href='#{data['docPdfUri']}']"
    assert_selector "#download-status .spinner-border[hidden]"
    assert_selector "#download-status .download-status-text", text: ""
  end

  test "renders IMG enabled and PDFs disabled when only image URI is available (e.g. Heritage reel)" do
    data = {
      "docPdfUri" => "",
      "pagePdfUri" => "",
      "pageImgUri" => "https://image.example.test/iiif/2/69429%2Fc1/full/max/0/default.jpg"
    }

    DownloadsController.stub(:download_data_for, data) do
      render_inline(DownloadToolbarComponent.new(document: build_doc(id: "oocihm.lac_reel_c4516", ark: "ark:/69429/m0reel"), page_num: 3))
    end

    assert_selector "#download-toolbar[data-arkpath='69429/m0reel']"
    assert_selector "#btn-download-img:not(.disabled)[href='#{data['pageImgUri']}']"
    assert_selector "#btn-download-page.disabled[aria-disabled='true']"
    assert_selector "#btn-download-full.disabled[aria-disabled='true']"
    assert_selector "#download-status .spinner-border[hidden]"
  end

  test "renders all buttons disabled with checking status on cache miss" do
    data = { "docPdfUri" => "", "pagePdfUri" => "", "pageImgUri" => "", "cacheHit" => false }

    DownloadsController.stub(:download_data_for, data) do
      render_inline(DownloadToolbarComponent.new(document: build_doc, page_num: 0))
    end

    assert_selector "#btn-download-img.disabled[aria-disabled='true']"
    assert_selector "#btn-download-page.disabled[aria-disabled='true']"
    assert_selector "#btn-download-full.disabled[aria-disabled='true']"
    assert_selector "#download-status .spinner-border:not([hidden])"
    assert_selector "#download-status .download-status-text", text: I18n.t("blacklight.tools.download_checking")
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
