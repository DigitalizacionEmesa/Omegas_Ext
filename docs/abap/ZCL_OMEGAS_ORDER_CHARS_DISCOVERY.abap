METHOD if_http_extension~handle_request.

  " Modo automático: el cliente no envía sales_documents; SAP los descubre por fecha.
  " Contrato automático:
  " {
  "   "created_from": "YYYYMMDD",
  "   "created_to": "YYYYMMDD",
  "   "after_sales_document": "0000000000",
  "   "page_size": 10
  " }
  " after_sales_document es un cursor, no una lista de pedidos.
  " Modo manual compatible: { "sales_documents": ["36038"] }

  TYPES:
    ty_sales_documents TYPE STANDARD TABLE OF vbak-vbeln WITH DEFAULT KEY,
    ty_vbeln_list TYPE STANDARD TABLE OF vbak-vbeln WITH DEFAULT KEY,
    BEGIN OF ty_request,
      sales_documents       TYPE ty_sales_documents,
      created_from          TYPE char8,
      created_to            TYPE char8,
      after_sales_document  TYPE vbak-vbeln,
      page_size             TYPE i,
    END OF ty_request,
    BEGIN OF ty_document,
      vbeln TYPE vbak-vbeln,
    END OF ty_document,
    ty_documents TYPE STANDARD TABLE OF ty_document WITH DEFAULT KEY,
    BEGIN OF ty_item,
      vbeln TYPE vbap-vbeln,
      matnr TYPE vbap-matnr,
      cuobj TYPE vbap-cuobj,
    END OF ty_item,
    ty_items TYPE STANDARD TABLE OF ty_item WITH DEFAULT KEY,
    BEGIN OF ty_row,
      sales_document       TYPE vbak-vbeln,
      material             TYPE vbap-matnr,
      characteristic_name  TYPE atnam,
      characteristic_value TYPE atwrt,
    END OF ty_row,
    ty_rows TYPE STANDARD TABLE OF ty_row WITH DEFAULT KEY,
    BEGIN OF ty_response,
      success                   TYPE abap_bool,
      message                   TYPE string,
      created_from              TYPE char8,
      created_to                TYPE char8,
      total_sales_documents     TYPE i,
      processed_sales_documents TYPE ty_vbeln_list,
      has_more                  TYPE abap_bool,
      next_sales_document       TYPE vbak-vbeln,
      rows                      TYPE ty_rows,
    END OF ty_response.

  DATA: ls_request              TYPE ty_request,
        ls_response             TYPE ty_response,
        lt_documents            TYPE ty_documents,
        lr_vbeln                TYPE RANGE OF vbak-vbeln,
        lv_requested_vbeln      TYPE vbak-vbeln,
        ls_document             TYPE ty_document,
        lt_items                TYPE ty_items,
        ls_item                 TYPE ty_item,
        lt_configuration        TYPE STANDARD TABLE OF conf_out,
        ls_configuration        TYPE conf_out,
        lt_conf_record          TYPE ibco2_instance_rec2,
        lv_body                 TYPE string,
        lv_json                 TYPE string,
        lv_date_from            TYPE sy-datum,
        lv_date_to              TYPE sy-datum,
        lv_after_vbeln          TYPE vbak-vbeln,
        lv_external_vbeln       TYPE vbak-vbeln,
        lv_external_matnr       TYPE vbap-matnr,
        lv_characteristic_value TYPE atwrt,
        lv_page_size            TYPE i,
        lv_select_count         TYPE i,
        lv_document_count      TYPE i,
        lv_total                TYPE i,
        lv_status               TYPE i VALUE 200,
        lv_reason               TYPE string VALUE 'OK',
        lv_subrc                TYPE sy-subrc.

  ls_response-success = abap_false.

  IF server->request->get_method( ) <> 'POST'.
    lv_status = 405.
    lv_reason = 'Method Not Allowed'.
    ls_response-message = 'Use POST with created_from and created_to (YYYYMMDD).'.
  ELSE.
    lv_body = server->request->get_cdata( ).
    IF lv_body IS INITIAL.
      lv_status = 400.
      lv_reason = 'Bad Request'.
      ls_response-message = 'The JSON request body is empty.'.
    ELSE.
      TRY.
          /ui2/cl_json=>deserialize(
            EXPORTING json = lv_body
            CHANGING  data = ls_request ).
        CATCH cx_root.
          lv_status = 400.
          lv_reason = 'Bad Request'.
          ls_response-message = 'Invalid JSON request body.'.
      ENDTRY.
    ENDIF.
  ENDIF.

  IF lv_status = 200 AND ls_request-sales_documents IS INITIAL.
    IF strlen( ls_request-created_from ) <> 8
       OR strlen( ls_request-created_to ) <> 8
       OR ls_request-created_from CN '0123456789'
       OR ls_request-created_to CN '0123456789'.
      lv_status = 400.
      lv_reason = 'Bad Request'.
      ls_response-message = 'Dates must use YYYYMMDD format.'.
    ELSE.
      lv_date_from = ls_request-created_from.
      lv_date_to = ls_request-created_to.
      CALL FUNCTION 'DATE_CHECK_PLAUSIBILITY'
        EXPORTING date = lv_date_from
        EXCEPTIONS plausibility_check_failed = 1 OTHERS = 2.
      IF sy-subrc <> 0.
        lv_status = 400.
        lv_reason = 'Bad Request'.
        ls_response-message = 'created_from is not a valid date.'.
      ELSE.
        CALL FUNCTION 'DATE_CHECK_PLAUSIBILITY'
          EXPORTING date = lv_date_to
          EXCEPTIONS plausibility_check_failed = 1 OTHERS = 2.
        IF sy-subrc <> 0 OR lv_date_from > lv_date_to.
          lv_status = 400.
          lv_reason = 'Bad Request'.
          ls_response-message = 'created_to is invalid or precedes created_from.'.
        ENDIF.
      ENDIF.
    ENDIF.
  ENDIF.

  IF lv_status = 200.
    lv_page_size = ls_request-page_size.
    IF lv_page_size <= 0.
      lv_page_size = 10.
    ENDIF.
    IF lv_page_size > 10.
      lv_page_size = 10.
    ENDIF.
    lv_select_count = lv_page_size + 1.

    lv_after_vbeln = ls_request-after_sales_document.
    IF lv_after_vbeln IS NOT INITIAL.
      CALL FUNCTION 'CONVERSION_EXIT_ALPHA_INPUT'
        EXPORTING input = lv_after_vbeln
        IMPORTING output = lv_after_vbeln.
    ENDIF.

    IF ls_request-sales_documents IS NOT INITIAL.
      " Conserva las consultas manuales existentes; la automática usa cursor/fechas.
      IF lines( ls_request-sales_documents ) > 10.
        lv_status = 413.
        lv_reason = 'Payload Too Large'.
        ls_response-message = 'Send no more than 10 sales orders per manual request.'.
      ELSE.
        LOOP AT ls_request-sales_documents INTO lv_requested_vbeln.
          IF lv_requested_vbeln IS INITIAL.
            CONTINUE.
          ENDIF.
          CALL FUNCTION 'CONVERSION_EXIT_ALPHA_INPUT'
            EXPORTING input = lv_requested_vbeln
            IMPORTING output = lv_requested_vbeln.
          APPEND VALUE #( sign = 'I' option = 'EQ' low = lv_requested_vbeln ) TO lr_vbeln.
        ENDLOOP.
        IF lr_vbeln IS INITIAL.
          lv_status = 400.
          lv_reason = 'Bad Request'.
          ls_response-message = 'sales_documents contains no valid sales order.'.
        ELSE.
          SELECT DISTINCT vbeln
            FROM vbak
            WHERE vbeln IN @lr_vbeln
            ORDER BY vbeln
            INTO TABLE @lt_documents.
          lv_total = lines( lt_documents ).
          ls_response-has_more = abap_false.
        ENDIF.
      ENDIF.
    ELSE.
      " El total se calcula en la primera página para no repetir el COUNT en cada cursor.
      IF lv_after_vbeln IS INITIAL.
        SELECT COUNT( DISTINCT vbeln )
          FROM vbak
          WHERE erdat >= @lv_date_from
            AND erdat <= @lv_date_to
          INTO @lv_total.
      ENDIF.

      SELECT DISTINCT vbeln
        FROM vbak
        WHERE erdat >= @lv_date_from
          AND erdat <= @lv_date_to
          AND vbeln > @lv_after_vbeln
        ORDER BY vbeln
        INTO TABLE @lt_documents
        UP TO @lv_select_count ROWS.

      IF lines( lt_documents ) > lv_page_size.
        ls_response-has_more = abap_true.
        lv_document_count = lines( lt_documents ).
        DELETE lt_documents INDEX lv_document_count.
      ELSE.
        ls_response-has_more = abap_false.
      ENDIF.
    ENDIF.

    ls_response-created_from = ls_request-created_from.
    ls_response-created_to = ls_request-created_to.
    ls_response-total_sales_documents = lv_total.

    LOOP AT lt_documents INTO ls_document.
      lv_external_vbeln = ls_document-vbeln.
      CALL FUNCTION 'CONVERSION_EXIT_ALPHA_OUTPUT'
        EXPORTING input = lv_external_vbeln
        IMPORTING output = lv_external_vbeln.
      APPEND lv_external_vbeln TO ls_response-processed_sales_documents.
      ls_response-next_sales_document = lv_external_vbeln.

      CLEAR lt_items.
      SELECT vbeln, matnr, cuobj
        FROM vbap
        WHERE vbeln = @ls_document-vbeln
        ORDER BY matnr, cuobj
        INTO TABLE @lt_items.

      LOOP AT lt_items INTO ls_item.
        IF ls_item-cuobj IS INITIAL.
          CONTINUE.
        ENDIF.

        CLEAR: lt_configuration, lt_conf_record.
        CALL FUNCTION 'VC_I_GET_CONFIGURATION'
          EXPORTING
            instance       = ls_item-cuobj
            language       = sy-langu
            print_sales    = 'X'
            iv_no_dialog   = 'X'
          IMPORTING
            /sapmp/conf_record = lt_conf_record
          TABLES
            configuration  = lt_configuration
          EXCEPTIONS
            instance_not_found  = 1
            internal_error      = 2
            no_class_allocation = 3
            instance_not_valid = 4
            OTHERS              = 5.

        lv_subrc = sy-subrc.
        IF lv_subrc <> 0.
          lv_status = 502.
          lv_reason = 'SAP Configuration Read Failed'.
          ls_response-message =
            |Configuration read failed for sales order { ls_item-vbeln } (return code { lv_subrc }).|.
          EXIT.
        ENDIF.

        LOOP AT lt_configuration INTO ls_configuration.
          lv_characteristic_value = ls_configuration-atwrt.
          CONDENSE lv_characteristic_value.
          IF lv_characteristic_value IS INITIAL.
            CONTINUE.
          ENDIF.

          CASE ls_configuration-atnam.
            WHEN 'GRP_HSK_TYPE'
              OR 'GRP_OMEGA_BRACKET_TYPE_TSD'
              OR 'GRP_OMEGA_BRACKET_TYPE_HEAD'
              OR 'GRP_OMEGA_BRACKET_TYPE_TRAV'
              OR 'GRP_OMEGA_BRACKET_QTY_PIT'
              OR 'GRP_TIE_BRACKET_QTY'
              OR 'GRP_TIE_BRACKET_TYPE'
              OR 'GRP_OMEGA_BRACKET_TYPE_PIT'.
              " Igual que /api/importar-pedidos: cualquier valor no vacío.
            WHEN 'GRP_TIE_BRACKET_OPT'.
              TRANSLATE lv_characteristic_value TO UPPER CASE.
              IF lv_characteristic_value <> 'Y'
                 AND lv_characteristic_value <> 'N'.
                CONTINUE.
              ENDIF.
            WHEN OTHERS.
              CONTINUE.
          ENDCASE.

          lv_external_vbeln = ls_item-vbeln.
          lv_external_matnr = ls_item-matnr.
          CALL FUNCTION 'CONVERSION_EXIT_ALPHA_OUTPUT'
            EXPORTING input = lv_external_vbeln
            IMPORTING output = lv_external_vbeln.
          CALL FUNCTION 'CONVERSION_EXIT_MATN1_OUTPUT'
            EXPORTING input = lv_external_matnr
            IMPORTING output = lv_external_matnr.

          APPEND VALUE ty_row(
            sales_document       = lv_external_vbeln
            material             = lv_external_matnr
            characteristic_name  = ls_configuration-atnam
            characteristic_value = ls_configuration-atwrt
          ) TO ls_response-rows.
        ENDLOOP.

        IF lv_status <> 200.
          EXIT.
        ENDIF.
      ENDLOOP.

      IF lv_status <> 200.
        EXIT.
      ENDIF.
    ENDLOOP.
  ENDIF.

  IF lv_status = 200.
    ls_response-success = abap_true.
    ls_response-message = 'Order characteristics retrieved.'.
  ELSE.
    CLEAR: ls_response-rows, ls_response-processed_sales_documents,
           ls_response-next_sales_document, ls_response-has_more.
  ENDIF.

  lv_json = /ui2/cl_json=>serialize(
    data        = ls_response
    pretty_name = /ui2/cl_json=>pretty_mode-low_case ).
  server->response->set_status( code = lv_status reason = lv_reason ).
  server->response->set_content_type( 'application/json; charset=utf-8' ).
  server->response->set_cdata( lv_json ).

ENDMETHOD.
