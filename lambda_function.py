import json
import os
import psycopg2
from psycopg2.extras import RealDictCursor


def lambda_handler(event, context):
    conn = None
    cursor = None

    try:
        # Connect using cluster endpoint
        conn = psycopg2.connect(
            host=os.environ['DB_HOST'],           # Aurora cluster endpoint
            port=int(os.environ.get('DB_PORT', 5432)),
            database=os.environ['DB_NAME'],
            user=os.environ['DB_USER'],
            password=os.environ['DB_PASSWORD'],
            connect_timeout=10,
            sslmode='require'                      # Aurora enforces SSL
        )

        cursor = conn.cursor(cursor_factory=RealDictCursor)

        # Example: Create table if not exists
        cursor.execute("""
            CREATE TABLE IF NOT EXISTS events (
                id SERIAL PRIMARY KEY,
                payload JSONB,
                created_at TIMESTAMP DEFAULT NOW()
            )
        """)

        # Write event payload to DB
        payload = event.get('body', event)
        if isinstance(payload, str):
            payload = json.loads(payload)

        cursor.execute(
            "INSERT INTO events (payload) VALUES (%s) RETURNING id, created_at",
            (json.dumps(payload),)
        )

        row = cursor.fetchone()
        conn.commit()

        return {
            'statusCode': 200,
            'body': json.dumps({
                'message': 'Record inserted successfully',
                'id': row['id'],
                'created_at': str(row['created_at'])
            })
        }

    except psycopg2.OperationalError as e:
        return {
            'statusCode': 503,
            'body': json.dumps({'error': f'DB connection failed: {str(e)}'})
        }
    except Exception as e:
        if conn:
            conn.rollback()
        return {
            'statusCode': 500,
            'body': json.dumps({'error': str(e)})
        }
    finally:
        if cursor:
            cursor.close()
        if conn:
            conn.close()
