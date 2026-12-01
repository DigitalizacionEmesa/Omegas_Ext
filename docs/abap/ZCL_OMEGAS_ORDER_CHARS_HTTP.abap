CLASS zcl_omegas_order_chars_http DEFINITION
  PUBLIC
  FINAL
  CREATE PUBLIC.

  PUBLIC SECTION.
    INTERFACES if_http_extension.

  PRIVATE SECTION.
    TYPES:
      ty_documents TYPE STANDARD TABLE OF vbak-vbeln WITH DEFAULT KEY,
      BEGIN OF ty_request,
        sales_documents TYPE ty_documents,
      END OF ty_request,
      BEGIN OF ty_row,
        sales_document       TYPE vbak-vbeln,
        material             TYPE vbap-matnr,
        characteristic_name  TYPE atnam,
        characteristic_value TYPE atwrt,
      END OF ty_row,
      ty_rows TYPE STANDARD TABLE OF ty_row WITH DEFAULT KEY,
      BEGIN OF ty_response,
        success                  TYPE abap_bool,
        message                  TYPE string,
        processed_sales_documents TYPE ty_documents,
        rows                     TYPE ty_rows,
      END OF ty_response,
      BEGIN OF ty_item,
        vbeln TYPE vbak-vbeln,
        matnr TYPE vbap-matnr,
        cuobj TYPE vbap-cuobj,
      END OF ty_item,
      ty_items TYPE STANDARD TABLE OF ty_item WITH DEFAULT KEY.

    METHODS send_json
      IMPORTING
        io_server TYPE REF TO if_http_server
        is_data   TYPE ty_response.
ENDCLASS.


CLASS zcl_omegas_order_chars_http IMPLEMENTATION.
  METHOD if_http_extension~handle_request.
    DATA: ls_request       TYPE ty_request,
          ls_response      TYPE ty_response,
          lt_items         TYPE ty_items,
          ls_item          TYPE ty_item,
          lt_configuration TYPE STANDARD TABLE OF conf_out,
          ls_configuration TYPE conf_out,
          lt_conf_record   TYPE ibco2_instance_rec2,
          lr_vbeln         TYPE RANGE OF vbak-vbeln,
          lv_body          TYPE string,
          lv_vbeln         TYPE vbak-vbeln,
          lv_external_vbeln TYPE vbak-vbeln,
          lv_external_matnr TYPE vbap-matnr,
          lv_characteristic_value TYPE atwrt,
          lv_document_count TYPE i,
          lv_subrc          TYPE sy-subrc.

    CLEAR ls_response.
    ls_response-success = abap_false.

    IF server->request->get_method( ) <> 'POST'.
      ls_response-message = 'Use POST with sales_documents in a JSON body.'.
      server->response->set_status( code = 405 reason = 'Method Not Allowed' ).
      me->send_json( io_server = server is_data = ls_response ).
      RETURN.
    ENDIF.

    lv_body = server->request->get_cdata( ).
    IF lv_body IS INITIAL.
      ls_response-message = 'The JSON request body is empty.'.
      server->response->set_status( code = 400 reason = 'Bad Request' ).
      me->send_json( io_server = server is_data = ls_response ).
      RETURN.
    ENDIF.

    TRY.
        /ui2/cl_json=>deserialize(
          EXPORTING json = lv_body
          CHANGING  data = ls_request ).
      CATCH cx_root.
        ls_response-message = 'Invalid JSON request body.'.
        server->response->set_status( code = 400 reason = 'Bad Request' ).
        me->send_json( io_server = server is_data = ls_response ).
        RETURN.
    ENDTRY.

    IF ls_request-sales_documents IS INITIAL.
      ls_response-message = 'sales_documents must contain at least one sales order.'.
      server->response->set_status( code = 400 reason = 'Bad Request' ).
      me->send_json( io_server = server is_data = ls_response ).
      RETURN.
    ENDIF.

    LOOP AT ls_request-sales_documents INTO lv_vbeln.
      IF lv_vbeln IS INITIAL.
        CONTINUE.
      ENDIF.
      CALL FUNCTION 'CONVERSION_EXIT_ALPHA_INPUT'
        EXPORTING input  = lv_vbeln
        IMPORTING output = lv_vbeln.
      APPEND VALUE #( sign = 'I' option = 'EQ' low = lv_vbeln ) TO lr_vbeln.
    ENDLOOP.

    IF lr_vbeln IS INITIAL.
      ls_response-message = 'sales_documents contains no valid sales order.'.
      server->response->set_status( code = 400 reason = 'Bad Request' ).
      me->send_json( io_server = server is_data = ls_response ).
      RETURN.
    ENDIF.

    DESCRIBE TABLE lr_vbeln LINES lv_document_count.
    IF lv_document_count > 100.
      ls_response-message = 'Send no more than 100 sales orders per request.'.
      server->response->set_status( code = 413 reason = 'Payload Too Large' ).
      me->send_json( io_server = server is_data = ls_response ).
      RETURN.
    ENDIF.

    "Mismo grano que ZSDR_ORDCHAR: documento, material y objeto de configuración.
    SELECT DISTINCT vbak~vbeln, vbap~matnr, vbap~cuobj
      FROM vbak
      INNER JOIN vbap ON vbap~vbeln = vbak~vbeln
      WHERE vbak~vbeln IN @lr_vbeln
      ORDER BY vbak~vbeln, vbap~matnr, vbap~cuobj
      INTO TABLE @lt_items.

    LOOP AT lt_items INTO ls_item.
      "Solo se confirman documentos encontrados en VBAK/VBAP.
      lv_external_vbeln = ls_item-vbeln.
      CALL FUNCTION 'CONVERSION_EXIT_ALPHA_OUTPUT'
        EXPORTING input  = lv_external_vbeln
        IMPORTING output = lv_external_vbeln.
      IF NOT line_exists( ls_response-processed_sales_documents[ table_line = lv_external_vbeln ] ).
        APPEND lv_external_vbeln TO ls_response-processed_sales_documents.
      ENDIF.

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
          instance_not_valid  = 4
          OTHERS              = 5.

      lv_subrc = sy-subrc.
      IF lv_subrc <> 0.
        CLEAR ls_response-rows.
        CLEAR ls_response-processed_sales_documents.
        ls_response-message = |Configuration read failed for sales order { ls_item-vbeln } (return code { lv_subrc }).|.
        server->response->set_status( code = 502 reason = 'SAP Configuration Read Failed' ).
        me->send_json( io_server = server is_data = ls_response ).
        RETURN.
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
            "Características permitidas con cualquier valor no vacío.
          WHEN 'GRP_TIE_BRACKET_OPT'.
            TRANSLATE lv_characteristic_value TO UPPER CASE.
            IF lv_characteristic_value <> 'Y' AND lv_characteristic_value <> 'N'.
              CONTINUE.
            ENDIF.
          WHEN OTHERS.
            CONTINUE.
        ENDCASE.

        lv_external_vbeln = ls_item-vbeln.
        lv_external_matnr = ls_item-matnr.
        CALL FUNCTION 'CONVERSION_EXIT_ALPHA_OUTPUT'
          EXPORTING input  = lv_external_vbeln
          IMPORTING output = lv_external_vbeln.
        CALL FUNCTION 'CONVERSION_EXIT_MATN1_OUTPUT'
          EXPORTING input  = lv_external_matnr
          IMPORTING output = lv_external_matnr.

        APPEND VALUE ty_row(
          sales_document       = lv_external_vbeln
          material             = lv_external_matnr
          characteristic_name  = ls_configuration-atnam
          characteristic_value = ls_configuration-atwrt ) TO ls_response-rows.
      ENDLOOP.
    ENDLOOP.

    ls_response-success = abap_true.
    ls_response-message = 'Order characteristics retrieved.'.
    server->response->set_status( code = 200 reason = 'OK' ).
    me->send_json( io_server = server is_data = ls_response ).
  ENDMETHOD.


  METHOD send_json.
    DATA lv_json TYPE string.

    lv_json = /ui2/cl_json=>serialize(
      data        = is_data
      pretty_name = /ui2/cl_json=>pretty_mode-low_case ).
    io_server->response->set_content_type( 'application/json; charset=utf-8' ).
    io_server->response->set_cdata( lv_json ).
  ENDMETHOD.
ENDCLASS.
